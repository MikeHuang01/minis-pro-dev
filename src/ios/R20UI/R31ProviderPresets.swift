import Foundation

/// Picker presets are initial form values only: no discovery, Keychain lookup,
/// model defaults, or network access. All credentials belong to the new instance.
struct R31ProviderPreset: Identifiable {
    enum WireFormat: String {
        case chat, responses, messages

        var type: ProviderType {
            switch self {
            case .chat: return .openAI
            case .responses: return .openAIResponses
            case .messages: return .anthropic
            }
        }

        var title: String {
            switch self {
            case .chat: return "OpenAI · Chat Completions"
            case .responses: return "OpenAI · Responses"
            case .messages: return "Anthropic · Messages"
            }
        }

        var requestSuffix: String {
            switch self {
            case .chat: return "/chat/completions"
            case .responses: return "/responses"
            case .messages: return "/v1/messages"
            }
        }
    }

    struct Endpoint: Identifiable {
        let format: WireFormat
        let baseURL: String
        let region: String?
        let englishRegion: String?

        init(_ format: WireFormat, _ baseURL: String, _ region: String? = nil, _ englishRegion: String? = nil) {
            self.format = format
            self.baseURL = baseURL
            self.region = region
            self.englishRegion = englishRegion
        }

        var id: String { format.rawValue + ":" + baseURL }
        // OpenAI stores the full versioned base. Anthropic’s SDK supplies
        // /v1/messages; its model discovery needs the same version prefix.
        var appendV1Suffix: Bool { format == .messages }

        var title: String {
            guard let region, let englishRegion else { return format.title }
            return R20UIStrings.text(region, englishRegion) + " · " + format.title
        }

        /// Validate the edited base without inferring a different wire format.
        /// Only the selected preset can allow plain HTTP (for user-owned LAN servers).
        func normalizedBase(_ input: String, local: Bool) -> String? {
            guard let checked = R31ProviderPreset.checkedURL(input, allowHTTP: local) else { return nil }
            if local, checked.host?.lowercased() == "your-computer.local" { return nil }
            let clean = checked.string ?? ""
            let stripped = URLBuilding.stripEndpointSuffix(clean)
            let lower = clean.lowercased().replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            let endpointSuffix = URLBuilding.endpointSuffixes.first { lower.hasSuffix($0) }
            if let endpointSuffix {
                let expected = format == .messages ? "/messages" : format.requestSuffix
                guard endpointSuffix == expected else { return nil }
            }
            let base = format == .messages && stripped.lowercased().hasSuffix("/v1")
                ? String(stripped.dropLast(3)) : stripped
            // Both local products mount Chat Completions under /v1. Accept a
            // bare server address; keep a supplied non-root proxy path verbatim.
            if local, endpointSuffix == nil, checked.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty {
                return URLBuilding.join(base, "/v1")
            }
            return base.isEmpty ? nil : base
        }
    }

    let id: String
    let name: String
    let englishName: String
    let endpoints: [Endpoint]
    let voiceTemplateID: String?

    init(_ id: String, _ name: String, _ englishName: String, _ endpoints: [Endpoint], voice: String? = nil) {
        self.id = id
        self.name = name
        self.englishName = englishName
        self.endpoints = endpoints
        self.voiceTemplateID = voice
    }

    var displayName: String { R20UIStrings.text(name, englishName) }

    static func canUseLocalKey(_ key: String, at base: String) -> Bool {
        key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || URLComponents(string: base)?.scheme?.lowercased() == "https"
    }

    static func checkedURL(_ raw: String, allowHTTP: Bool) -> URLComponents? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.contains("\\"), input.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: input), let scheme = components.scheme?.lowercased(),
              (scheme == "https" || (allowHTTP && scheme == "http")),
              let host = components.host, !host.isEmpty, components.url != nil,
              components.user == nil, components.password == nil,
              components.percentEncodedQuery == nil, components.percentEncodedFragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        // Joiners use the decoded path. Do not accept escapes which would
        // become new path separators, or segments a server could resolve away.
        let encodedPath = components.percentEncodedPath.lowercased()
        guard !encodedPath.contains("%2f"), !encodedPath.contains("%5c"),
              !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              components.path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return components
    }

    // Vendor references (public documentation, not live API probes):
    // DeepSeek: https://api-docs.deepseek.com/ and /guides/anthropic_api/
    // Kimi: https://platform.kimi.com/docs/api/chat.md and https://platform.kimi.ai/docs/api/chat.md
    // Zhipu: https://docs.bigmodel.cn/api-reference/模型-api/对话补全.md
    // Bailian: https://www.alibabacloud.com/help/en/model-studio/compatibility-of-openai-with-dashscope
    // Other Bailian regions can require a workspace-specific URL; do not guess.
    // MiniMax: https://platform.minimax.cn/docs/api-reference/text-openai-api.md
    // and https://platform.minimax.io/docs/api-reference/text-anthropic-api.md (same page names in both regions).
    // Ark: https://docs.volcengine.com/docs/ark/chat-api and official volcengine-python-sdk.
    // StepFun: https://github.com/stepfun-ai/Step-3.5-Flash
    // MiMo: https://mimo.mi.com/docs/en-US/quick-start/summary/first-api-call.md
    // SiliconFlow: https://docs.siliconflow.cn/docs/api/chat-completions-post
    // and https://docs.siliconflow.com/en/api-reference/chat-completions/chat-completions.md
    // Groq: https://console.groq.com/docs/openai ; Mistral: https://github.com/mistralai/client-python
    // Together: https://github.com/togethercomputer/together-python
    // Fireworks: https://docs.fireworks.ai/api-reference/post-chatcompletions.md
    // Cerebras: https://inference-docs.cerebras.ai/resources/openai.md
    // OpenCode: https://opencode.ai/docs/console/models.md (formats vary by model).
    // NVIDIA: https://docs.api.nvidia.com/nim/reference/llm-apis (hosted catalog, not self-hosted NIM).
    // Hugging Face: https://github.com/huggingface/hub-docs/blob/main/docs/inference-providers/index.md
    // ModelScope: https://modelscope.cn/docs/model-service/API-Inference/intro.md
    // Qianfan: https://github.com/baidubce/bce-qianfan-sdk and https://cloud.baidu.com/doc/qianfan/
    // LongCat: https://longcat.chat/platform/docs/zh/
    static let cloud: [Self] = [
        .init("deepseek", "DeepSeek", "DeepSeek", [
            .init(.chat, "https://api.deepseek.com/v1"),
            .init(.messages, "https://api.deepseek.com/anthropic"),
        ]),
        .init("kimi", "Kimi 开放平台", "Kimi API", [
            .init(.chat, "https://api.moonshot.cn/v1", "中国大陆", "Mainland China"),
            .init(.chat, "https://api.moonshot.ai/v1", "国际", "International"),
        ]),
        .init("zhipu", "智谱开放平台", "Zhipu AI", [
            .init(.chat, "https://open.bigmodel.cn/api/paas/v4"),
        ]),
        .init("dashscope", "阿里云百炼", "Alibaba Model Studio", [
            .init(.chat, "https://dashscope.aliyuncs.com/compatible-mode/v1", "中国大陆", "Mainland China"),
        ], voice: "alibaba"),
        .init("minimax", "MiniMax", "MiniMax", [
            .init(.chat, "https://api.minimax.cn/v1", "中国大陆", "Mainland China"),
            .init(.messages, "https://api.minimax.cn/anthropic", "中国大陆", "Mainland China"),
            .init(.chat, "https://api.minimax.io/v1", "国际", "International"),
            .init(.messages, "https://api.minimax.io/anthropic", "国际", "International"),
        ], voice: "minimax"),
        .init("doubao", "豆包 · 火山方舟", "Doubao · Volcengine Ark", [
            .init(.chat, "https://ark.cn-beijing.volces.com/api/v3", "北京", "Beijing"),
        ], voice: "doubao"),
        .init("stepfun", "阶跃星辰", "StepFun", [
            .init(.chat, "https://api.stepfun.com/v1"),
        ]),
        .init("mimo", "小米 MiMo", "Xiaomi MiMo", [
            .init(.chat, "https://api.xiaomimimo.com/v1"),
            .init(.responses, "https://api.xiaomimimo.com/v1"),
            .init(.messages, "https://api.xiaomimimo.com/anthropic"),
        ], voice: "mimo"),
        .init("siliconflow", "硅基流动", "SiliconFlow", [
            .init(.chat, "https://api.siliconflow.cn/v1", "中国大陆", "Mainland China"),
            .init(.chat, "https://api.siliconflow.com/v1", "国际", "International"),
        ]),
        .init("groq", "Groq", "Groq", [
            .init(.chat, "https://api.groq.com/openai/v1"),
        ]),
        .init("mistral", "Mistral", "Mistral", [
            .init(.chat, "https://api.mistral.ai/v1"),
        ]),
        .init("together", "Together AI", "Together AI", [
            .init(.chat, "https://api.together.xyz/v1"),
        ]),
        .init("fireworks", "Fireworks AI", "Fireworks AI", [
            .init(.chat, "https://api.fireworks.ai/inference/v1"),
        ]),
        .init("cerebras", "Cerebras", "Cerebras", [
            .init(.chat, "https://api.cerebras.ai/v1"),
        ]),
        .init("opencode", "OpenCode Console", "OpenCode Console", [
            .init(.chat, "https://opencode.ai/inference/openai/v1"),
            .init(.responses, "https://opencode.ai/inference/openai/v1"),
            .init(.messages, "https://opencode.ai/inference/anthropic"),
        ]),
        .init("nvidia-nim", "NVIDIA NIM", "NVIDIA NIM", [
            .init(.chat, "https://integrate.api.nvidia.com/v1"),
        ]),
        .init("huggingface", "Hugging Face", "Hugging Face", [
            .init(.chat, "https://router.huggingface.co/v1"),
        ]),
        .init("modelscope", "魔搭社区", "ModelScope", [
            .init(.chat, "https://api-inference.modelscope.cn/v1"),
        ]),
        .init("qianfan", "百度智能云千帆", "Baidu Qianfan", [
            .init(.chat, "https://qianfan.baidubce.com/v2"),
        ]),
        .init("longcat", "美团 LongCat", "Meituan LongCat", [
            .init(.chat, "https://api.longcat.chat/openai/v1"),
        ]),
    ]

    // https://docs.ollama.com/api/openai-compatibility
    // https://lmstudio.ai/docs/developer/openai-compat
    // Never suggest localhost on iPhone: the user must enter their server address.
    static let local: [Self] = [
        .init("ollama", "Ollama", "Ollama", [.init(.chat, "http://your-computer.local:11434/v1")]),
        .init("lm-studio", "LM Studio", "LM Studio", [.init(.chat, "http://your-computer.local:1234/v1")]),
    ]
}
