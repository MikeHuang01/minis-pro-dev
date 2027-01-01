import Foundation
import XCTest
@testable import Minis

final class R31ProviderPresetTests: XCTestCase {
    private func preset(_ id: String) throws -> R31ProviderPreset {
        try XCTUnwrap((R31ProviderPreset.cloud + R31ProviderPreset.local).first { $0.id == id })
    }

    func testCloudPresetIDsAndOptionsAreUniqueAndComplete() throws {
        let expected = ["deepseek", "kimi", "zhipu", "dashscope", "minimax", "doubao", "stepfun", "mimo",
                        "siliconflow", "groq", "mistral", "together", "fireworks", "cerebras", "opencode",
                        "nvidia-nim", "huggingface", "modelscope", "qianfan", "longcat"]
        XCTAssertEqual(R31ProviderPreset.cloud.map { $0.id }, expected)
        XCTAssertEqual(R31ProviderPreset.local.map { $0.id }, ["ollama", "lm-studio"])
        for item in R31ProviderPreset.cloud {
            XCTAssertFalse(item.endpoints.isEmpty, item.id)
            XCTAssertEqual(Set(item.endpoints.map { $0.id }).count, item.endpoints.count, item.id)
            for endpoint in item.endpoints {
                let base = try XCTUnwrap(endpoint.normalizedBase(endpoint.baseURL, local: false), item.id)
                XCTAssertEqual(base, endpoint.baseURL, item.id)
                XCTAssertEqual(URL(string: base)?.scheme, "https", item.id)
                XCTAssertEqual(endpoint.appendV1Suffix, endpoint.format == .messages, item.id)
            }
        }
    }

    func testRegionalPathsAndProtocolDoNotOverlap() throws {
        let kimi = try preset("kimi")
        XCTAssertEqual(kimi.endpoints.map { $0.baseURL }, ["https://api.moonshot.cn/v1", "https://api.moonshot.ai/v1"])
        let minimax = try preset("minimax")
        XCTAssertEqual(minimax.endpoints.map { $0.format.type }, [.openAI, .anthropic, .openAI, .anthropic])
        XCTAssertEqual(minimax.endpoints.map { $0.baseURL }, ["https://api.minimax.cn/v1", "https://api.minimax.cn/anthropic",
                                                              "https://api.minimax.io/v1", "https://api.minimax.io/anthropic"])
        let mimo = try preset("mimo")
        XCTAssertEqual(mimo.endpoints.map { $0.format.type }, [.openAI, .openAIResponses, .anthropic])
        XCTAssertEqual(mimo.endpoints[0].baseURL, mimo.endpoints[1].baseURL)
        XCTAssertNotEqual(mimo.endpoints[0].id, mimo.endpoints[1].id)
    }

    func testRequestJoiningMatchesDocumentedVersionedAndPrefixedPaths() throws {
        let fixtures: [(String, R31ProviderPreset.WireFormat, String)] = [
            ("deepseek", .chat, "https://api.deepseek.com/v1/chat/completions"),
            ("deepseek", .messages, "https://api.deepseek.com/anthropic/v1/messages"),
            ("zhipu", .chat, "https://open.bigmodel.cn/api/paas/v4/chat/completions"),
            ("dashscope", .chat, "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions"),
            ("doubao", .chat, "https://ark.cn-beijing.volces.com/api/v3/chat/completions"),
            ("mimo", .responses, "https://api.xiaomimimo.com/v1/responses"),
            ("groq", .chat, "https://api.groq.com/openai/v1/chat/completions"),
            ("fireworks", .chat, "https://api.fireworks.ai/inference/v1/chat/completions"),
            ("opencode", .chat, "https://opencode.ai/inference/openai/v1/chat/completions"),
            ("opencode", .messages, "https://opencode.ai/inference/anthropic/v1/messages"),
            ("qianfan", .chat, "https://qianfan.baidubce.com/v2/chat/completions"),
            ("longcat", .chat, "https://api.longcat.chat/openai/v1/chat/completions"),
        ]
        for (id, format, expected) in fixtures {
            let item = try preset(id)
            let endpoint = try XCTUnwrap(item.endpoints.first { $0.format == format }, id)
            let base = try XCTUnwrap(endpoint.normalizedBase(endpoint.baseURL, local: false), id)
            XCTAssertEqual(URLBuilding.join(base, format.requestSuffix), expected, id)
            XCTAssertEqual(endpoint.normalizedBase("  " + expected + "/  ", local: false), base, id)
        }
    }

    func testEditedBasesAreValidatedWithoutChangingProtocol() throws {
        let item = try preset("mimo")
        let chat = try XCTUnwrap(item.endpoints.first { $0.format == .chat })
        let responses = try XCTUnwrap(item.endpoints.first { $0.format == .responses })
        let messages = try XCTUnwrap(item.endpoints.first { $0.format == .messages })
        XCTAssertEqual(chat.normalizedBase("https://custom.example/relay/v2/", local: false), "https://custom.example/relay/v2")
        XCTAssertEqual(messages.normalizedBase("https://custom.example/anthropic/v1/", local: false), "https://custom.example/anthropic")
        XCTAssertNil(chat.normalizedBase("https://custom.example/v1/responses", local: false))
        XCTAssertNil(responses.normalizedBase("https://custom.example/v1/chat/completions", local: false))
        XCTAssertNil(messages.normalizedBase("https://custom.example/v1/chat/completions", local: false))
        for invalid in ["", "api.example/v1", "//api.example/v1", "file:///tmp/api", "http://api.example/v1",
                        "https://api.example:0/v1", "https://api.example:65536/v1", "https://key@api.example/v1",
                        "https://api.example/v1?token=bad", "https://api.example/v1#part", "https://api.example/a b",
                        "https://api.example/v1/%2e%2e", "https://api.example/v1/%2Fresponses"] {
            XCTAssertNil(chat.normalizedBase(invalid, local: false), invalid)
        }
    }

    func testLocalServersRequireUserAddressAndHTTPSForCredentials() throws {
        let ollama = try XCTUnwrap(preset("ollama").endpoints.first)
        let lmStudio = try XCTUnwrap(preset("lm-studio").endpoints.first)
        XCTAssertNil(ollama.normalizedBase("", local: true))
        XCTAssertNil(ollama.normalizedBase(ollama.baseURL, local: true))
        XCTAssertNil(lmStudio.normalizedBase(lmStudio.baseURL, local: true))
        let lan = try XCTUnwrap(ollama.normalizedBase("http://192.168.10.4:11434/", local: true))
        XCTAssertEqual(URLBuilding.join(lan, ollama.format.requestSuffix), "http://192.168.10.4:11434/v1/chat/completions")
        XCTAssertEqual(lmStudio.normalizedBase("https://studio.example:1234/v1/chat/completions", local: true), "https://studio.example:1234/v1")
        XCTAssertTrue(R31ProviderPreset.canUseLocalKey("", at: lan))
        XCTAssertFalse(R31ProviderPreset.canUseLocalKey("example-key", at: lan))
        XCTAssertTrue(R31ProviderPreset.canUseLocalKey("example-key", at: "https://studio.example:1234/v1"))
    }

    func testOnlyOverlappingNativeVoiceRowsAreFoldedIntoCloudPresets() {
        let folded = R31ProviderPreset.cloud.compactMap { $0.voiceTemplateID }
        XCTAssertEqual(Set(folded), Set(["minimax", "alibaba", "doubao", "mimo"]))
        XCTAssertEqual(folded.count, Set(folded).count)
    }
}
