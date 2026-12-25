import Foundation

// R18 P2: pure-value drafts for the display side of the transcript.
//
// `ChatMessage` / `AssistantBlock` are observable reference types and are only
// created on the main actor by `materialize()`. Everything expensive about
// turning a persisted RawMessage into UI rows — reminder/attachment stripping,
// long-text splitting, tool-input JSON parsing — produces these immutable
// values instead, so it can run off the main thread.

/// Value-only twin of `AssistantBlock` for the persisted (non-streaming) path.
struct AssistantBlockDraft: Sendable {
    var kind: AssistantBlockKind
    var content: String
    var toolStatus: ToolBlockStatus?
    let toolUseId: String?
    var toolSummary: String?
    var toolInputArgs: String?
    var browserURL: String?
    var imageFilePath: String?

    init(kind: AssistantBlockKind, content: String, toolStatus: ToolBlockStatus? = nil, toolUseId: String? = nil) {
        self.kind = kind
        self.content = content
        self.toolStatus = toolStatus
        self.toolUseId = toolUseId
    }

    func materialize() -> AssistantBlock {
        let block = AssistantBlock(kind: kind, content: content, toolStatus: toolStatus, toolUseId: toolUseId)
        block.toolSummary = toolSummary
        block.toolInputArgs = toolInputArgs
        block.browserURL = browserURL
        block.imageFilePath = imageFilePath
        return block
    }
}

/// Value-only twin of a freshly built `ChatMessage` (before the loadSession
/// merge/compact passes, which still run on the main actor).
struct ChatMessageDraft: Sendable {
    let role: ChatMessageRole
    let content: String
    var blocks: [AssistantBlockDraft]
    var attachments: [AttachmentMeta] = []
    var usage: TokenUsage?
    var completedAt: Date?
    var streamInterruptCount: Int = 0
    var error: String?

    init(role: ChatMessageRole, content: String, blocks: [AssistantBlockDraft] = []) {
        self.role = role
        self.content = content
        self.blocks = blocks
    }

    /// Main-actor only. Allocates the observable objects from immutable data;
    /// no parsing, regex or JSON work happens here.
    func materialize(id: UUID = UUID()) -> ChatMessage {
        let msg = ChatMessage(id: id, role: role, content: content)
        msg.blocks = blocks.map { $0.materialize() }
        msg.attachments = attachments
        msg.usage = usage
        msg.completedAt = completedAt
        msg.streamInterruptCount = streamInterruptCount
        msg.error = error
        return msg
    }
}
