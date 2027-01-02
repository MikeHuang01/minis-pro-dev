import Foundation

/// Only stable, recognized API fields may leave the transient HTTP error parser.
/// No message text, URL, account identifier or arbitrary field is retained.
enum R32Refusal: Equatable, Sendable {
    case context, model, tools, messages, parameters, access, conversation

    var copy: (String, String) {
        switch self {
        case .conversation: return ("服务端拒绝会话关联（HTTP 400 · 11128）。", "Conversation rejected (HTTP 400 · 11128).")
        case .context: return ("请求超出上下文限制（HTTP 400）。请检查压缩范围。", "Context limit exceeded (HTTP 400). Check compaction settings.")
        case .model: return ("服务不接受此模型（HTTP 400）。请核对当前区域的模型目录。", "Model rejected (HTTP 400). Check the regional catalog.")
        case .tools: return ("服务不接受工具定义或选择（HTTP 400）。", "Tool definition or selection rejected (HTTP 400).")
        case .messages: return ("服务不接受消息格式或顺序（HTTP 400）。", "Message format or order rejected (HTTP 400).")
        case .parameters: return ("服务不接受模型参数（HTTP 400）。请检查输出上限和推理设置。", "Model parameters rejected (HTTP 400). Check output and reasoning settings.")
        case .access: return ("当前账号无此模型的使用权限（HTTP 400）。请核对套餐。", "Model access denied (HTTP 400). Check your plan.")
        }
    }

    static func classify(_ data: Data) -> Self? {
        guard !data.isEmpty, data.count <= 8192,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // Accept the common data envelope as well as the API's Response envelope.
        // Classification still uses only a recognized code or parameter name;
        // arbitrary message text is never inspected or retained.
        let response = root["Response"] as? [String: Any]
            ?? root["data"] as? [String: Any]
            ?? root
        let error = (response["error"] ?? response["Error"]) as? [String: Any] ?? response
        let code = ((error["code"] ?? error["Code"]) as? String)?.lowercased()
        if code == "11128" || ((error["code"] ?? error["Code"]) as? Int) == 11128 { return .conversation }
        switch code {
        case "context_length_exceeded", "context_window_exceeded": return .context
        case "model_not_found", "invalid_model", "unsupported_model": return .model
        case "model_access_denied", "model_permission_denied": return .access
        case "invalid_tool_schema", "invalid_function_parameters": return .tools
        case "invalid_messages", "invalid_message_format": return .messages
        default: break
        }
        guard let field = error["param"] as? String else { return nil }
        switch field.prefix(while: { $0 != "[" && $0 != "." }) {
        case "model": return .model
        case "tools", "tool_choice", "functions": return .tools
        case "messages": return .messages
        case "reasoning_effort", "temperature", "max_tokens", "max_completion_tokens", "top_p": return .parameters
        default: return nil
        }
    }
}
