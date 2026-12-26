import Foundation
import JavaScriptCore

/// R19.7 [BOT-OFFICIAL] compatibility harness.
///
/// Runs in the shipping runtime (`ProviderDefinitionRuntime.swift`) on the CI
/// macOS Swift toolchain — this is the gate that actually executes
/// JavaScriptCore. Compile with:
///   swiftc src/ios/Providers/ProviderDefinitionRuntime.swift \
///          src/ios/MinisTests/Standalone/R197BotOfficialCompatTests.swift \
///          -o /tmp/r197-bot-compat && /tmp/r197-bot-compat
///
/// Coverage groups:
///   A. P0 install / class recognition / static metadata normalization
///   B. P1 official rules (rename + when.hasTools/hasImages/config.*)
///   C. P1 instance url/headers/params/messages/tools/system/auth + ctx shape
///   D. P1 host.fetch official response shape (properties vs functions)
///   E. P2 Provider models()/send() — non-streaming and streaming generator
///   F. P2 capabilities downgrade / notAvailable
///   G. P3 host.store/crypto/base64/supports boundaries (honest no-op)
///   H. Legacy R19.5/R19.6 contract preserved (no regressions)
@main
struct R197BotOfficialCompatHarness {
    static func main() {
        var failures = 0
        var checks = 0
        func check(_ label: String, _ ok: Bool, _ detail: String = "") {
            checks += 1
            if ok {
                print("PASS \(label)")
            } else {
                print("FAIL \(label)\(detail.isEmpty ? "" : " — \(detail)")")
                failures += 1
            }
        }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r197-bot-\(UUID().uuidString)", isDirectory: true)
        let previousEnabled = UserDefaults.standard.object(forKey: "modelProviderDefinitions.enabled") as? Bool
        var configKeysToClean: [String] = []
        var storeKeysToClean: [String] = []
        defer {
            if let previousEnabled {
                UserDefaults.standard.set(previousEnabled, forKey: "modelProviderDefinitions.enabled")
            } else {
                UserDefaults.standard.removeObject(forKey: "modelProviderDefinitions.enabled")
            }
            for key in configKeysToClean { UserDefaults.standard.removeObject(forKey: key) }
            for key in storeKeysToClean { UserDefaults.standard.removeObject(forKey: key) }
            try? fm.removeItem(at: root)
        }

        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let runtime = ProviderDefinitionRuntime(
                directory: root.appendingPathComponent("ProviderDefinitions", isDirectory: true))
            runtime.isEnabled = true

            let baseURL = URL(string: "https://api.example.test/v1/chat")!
            var baseRequest = URLRequest(url: baseURL)
            baseRequest.httpMethod = "POST"
            baseRequest.httpBody = Data("{\"model\":\"gpt-4o\",\"messages\":[]}".utf8)
            baseRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

            // =============================================================
            // A. P0 — install / class recognition / static metadata
            // =============================================================
            let officialSource = """
            class MyAPI extends Provider {
              static id = 'com.example.my';
              static name = 'My API';
              static version = '1.0.0';
              static api = 1;
              static format = 'openai-chat';
              static fields = [
                { key: 'baseURL', type: 'text', label: 'Base URL', required: true, default: 'https://api.example.com' },
                { key: 'apiKey', type: 'secret', label: 'API Key', required: true },
              ];
              async models(ctx) { return [{ id: 'a', name: 'A', context: 128000 }]; }
              async *send(req, ctx) { yield { choices: [{ index: 0, delta: { content: 'Hello' }, finish_reason: 'stop' }] }; }
            }
            registerProvider(MyAPI);
            """
            let official = try runtime.install(source: officialSource, name: "official-myapi")
            check("A1 install accepts official Provider class without running top-level",
                  official.botClassName == "MyAPI" && official.botBaseClass == "Provider",
                  "class=\(official.botClassName ?? "nil") base=\(official.botBaseClass ?? "nil")")
            check("A2 static id/name/version/api/format normalized",
                  official.botProviderId == "com.example.my" && official.name == "My API"
                  && official.version == "1.0.0" && official.botAPIVersion == 1
                  && official.botFormat == "openai-chat",
                  "id=\(official.botProviderId ?? "nil") format=\(official.botFormat ?? "nil")")
            check("A3 static fields normalized (secret/text + required/default)",
                  official.botFields?.count == 2
                  && official.botFields?[0].key == "baseURL"
                  && official.botFields?[0].defaultValue == "https://api.example.com"
                  && official.botFields?[1].isSecret == true,
                  "fields=\(String(describing: official.botFields))")
            check("A4 send/models method presence detected",
                  official.botHasSend == true && official.botHasModelsMethod == true,
                  "send=\(String(describing: official.botHasSend)) models=\(String(describing: official.botHasModelsMethod))")
            check("A5 method inventory includes official methods",
                  Set(official.botMethods ?? []).isSuperset(of: ["send", "models"]),
                  "methods=\(String(describing: official.botMethods))")

            // A6: all four official base classes are recognized.
            for (baseClass, id) in [("OpenAIProvider", "com.example.oai"),
                                    ("OpenAIResponsesProvider", "com.example.oair"),
                                    ("AnthropicProvider", "com.example.ant"),
                                    ("GeminiProvider", "com.example.gem")] {
                let src = """
                class C extends \(baseClass) {
                  static id = '\(id)';
                  static name = 'C \(baseClass)';
                  static api = 1;
                }
                registerProvider(C);
                """
                let def = try runtime.install(source: src, name: "base-\(baseClass)")
                check("A6 \(baseClass) recognized as official base",
                      def.botBaseClass == baseClass && def.botProviderId == id,
                      "base=\(def.botBaseClass ?? "nil")")
            }

            // A7: a file that is NOT a provider definition must not be treated as one.
            let flat = try runtime.install(
                source: "function onRequest(r){ return r; }", name: "flat-only")
            check("A7 non-Bot flat definition is not misclassified",
                  flat.botClassName == nil && flat.botHasSend == nil,
                  "class=\(String(describing: flat.botClassName))")

            // A8: syntax error in an official file is rejected before execution.
            do {
                _ = try runtime.install(source: "class X extends Provider { static id = ", name: "bad")
                check("A8 malformed official file rejected", false)
            } catch let error as NSError {
                check("A8 malformed official file rejected with code 1",
                      error.domain == "ProviderDefinition" && error.code == 1, "code=\(error.code)")
            }

            // A9: install must NOT execute top-level code (a throwing top-level
            // statement would fail the install if it ran).
            let sideEffect = """
            class T extends OpenAIProvider { static id = 'com.example.t'; static api = 1; }
            registerProvider(T);
            throw new Error('top-level must not run');
            """
            do {
                let def = try runtime.install(source: sideEffect, name: "top-level-throw")
                check("A9 top-level code does not execute at install", def.botProviderId == "com.example.t",
                      "id=\(def.botProviderId ?? "nil")")
            } catch {
                check("A9 top-level code does not execute at install", false, String(describing: error))
            }

            // =============================================================
            // B. P1 — official rules: rename + when predicates
            // =============================================================
            let ruleSource = """
            class MyRelay extends OpenAIProvider {
              static id = 'com.example.relay';
              static name = 'My Relay';
              static api = 1;
              static fields = [
                { key: 'region', type: 'select', label: 'Region', options: ['us', 'eu'], default: 'us' }
              ];
              rules = [
                { when: { model: 'gpt-*', hasTools: true }, set: { parallel_tool_calls: false } },
                { default: { temperature: 0.7 }, remove: ['store'], rename: { max_tokens: 'max_completion_tokens' } },
              ];
              headers(headers, ctx) { headers['X-Region'] = ctx.config.region; return headers; }
            }
            registerProvider(MyRelay);
            """
            let relay = try runtime.install(source: ruleSource, name: "official-relay")
            check("B1 official rules parsed: rename + when.hasTools",
                  relay.botRules?.count == 2
                  && relay.botRules?[0].when?.objectValue?["hasTools"]?.boolValue == true
                  && relay.botRules?[1].rename?["max_tokens"] == "max_completion_tokens",
                  "rules=\(String(describing: relay.botRules))")
            runtime.setAssociated(relay.id, providerId: "relay", associated: true)
            let relayConfigKey = "modelProviderDefinition.config.\(relay.id)"
            configKeysToClean.append(relayConfigKey)
            configKeysToClean.append("modelProviderDefinition.config.com.example.relay")
            UserDefaults.standard.set(["region": "eu"], forKey: relayConfigKey)

            var relayRequest = URLRequest(url: baseURL)
            relayRequest.httpMethod = "POST"
            relayRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            relayRequest.httpBody = Data("""
            {"model":"gpt-4o","store":true,"max_tokens":100,"messages":[],"tools":[{"type":"function"}]}
            """.utf8)
            let relayPrepared = try runtime.prepare(relayRequest, providerId: "relay")
            let relayBody = (try? JSONSerialization.jsonObject(with: relayPrepared.httpBody ?? Data())) as? [String: Any]
            check("B2 rule rename moves max_tokens → max_completion_tokens and removes old key",
                  (relayBody?["max_completion_tokens"] as? NSNumber)?.intValue == 100
                  && relayBody?["max_tokens"] == nil,
                  "body=\(String(describing: relayBody))")
            check("B3 rule default applies temperature and remove deletes store",
                  (relayBody?["temperature"] as? NSNumber)?.doubleValue == 0.7
                  && relayBody?["store"] == nil,
                  "body=\(String(describing: relayBody))")
            check("B4 rule when.hasTools:true matched (parallel_tool_calls set)",
                  (relayBody?["parallel_tool_calls"] as? NSNumber)?.boolValue == false,
                  "body=\(String(describing: relayBody))")
            check("B5 instance headers(headers, ctx) reads typed ctx.config",
                  relayPrepared.value(forHTTPHeaderField: "X-Region") == "eu",
                  "region=\(relayPrepared.value(forHTTPHeaderField: "X-Region") ?? "nil")")

            // B6: hasTools:true must NOT match when the request has no tools.
            var noToolsRequest = relayRequest
            noToolsRequest.httpBody = Data("""
            {"model":"gpt-4o","store":true,"max_tokens":5,"messages":[]}
            """.utf8)
            let noToolsPrepared = try runtime.prepare(noToolsRequest, providerId: "relay")
            let noToolsBody = (try? JSONSerialization.jsonObject(with: noToolsPrepared.httpBody ?? Data())) as? [String: Any]
            check("B6 when.hasTools:true does not fire without tools",
                  noToolsBody?["parallel_tool_calls"] == nil,
                  "body=\(String(describing: noToolsBody))")

            // B7: when.config.<field> gating.
            let configRuleSource = """
            class Cfg extends OpenAIProvider {
              static id = 'com.example.cfg'; static api = 1;
              static fields = [{ key: 'region', type: 'text', label: 'Region', default: 'us' }];
              rules = [{ when: { 'config.region': 'eu' }, set: { only_eu: true } }];
            }
            registerProvider(Cfg);
            """
            let cfg = try runtime.install(source: configRuleSource, name: "config-rule")
            runtime.setAssociated(cfg.id, providerId: "cfg", associated: true)
            let cfgKey = "modelProviderDefinition.config.\(cfg.id)"
            configKeysToClean.append(cfgKey)
            configKeysToClean.append("modelProviderDefinition.config.com.example.cfg")
            UserDefaults.standard.set(["region": "eu"], forKey: cfgKey)
            let cfgPrepared = try runtime.prepare(baseRequest, providerId: "cfg")
            let cfgBody = (try? JSONSerialization.jsonObject(with: cfgPrepared.httpBody ?? Data())) as? [String: Any]
            check("B7 when['config.region'] matches the effective field value",
                  (cfgBody?["only_eu"] as? NSNumber)?.boolValue == true,
                  "body=\(String(describing: cfgBody))")

            // B8: when.hasImages gating.
            let imageRuleSource = """
            class Img extends OpenAIProvider {
              static id = 'com.example.img'; static api = 1;
              rules = [
                { when: { hasImages: true }, set: { image_mode: true } },
                { when: { hasImages: false }, set: { text_mode: true } }
              ];
            }
            registerProvider(Img);
            """
            let img = try runtime.install(source: imageRuleSource, name: "image-rule")
            runtime.setAssociated(img.id, providerId: "img", associated: true)
            var imageRequest = URLRequest(url: baseURL)
            imageRequest.httpMethod = "POST"
            imageRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            imageRequest.httpBody = Data("""
            {"model":"m","messages":[{"role":"user","content":[
              {"type":"text","text":"what is this"},
              {"type":"image_url","image_url":{"url":"data:image/png;base64,AAAA"}}]}]}
            """.utf8)
            let imagePrepared = try runtime.prepare(imageRequest, providerId: "img")
            let imageBody = (try? JSONSerialization.jsonObject(with: imagePrepared.httpBody ?? Data())) as? [String: Any]
            check("B8 when.hasImages:true matches a multimodal message",
                  (imageBody?["image_mode"] as? NSNumber)?.boolValue == true
                  && imageBody?["text_mode"] == nil,
                  "body=\(String(describing: imageBody))")
            let textPrepared = try runtime.prepare(baseRequest, providerId: "img")
            let textBody = (try? JSONSerialization.jsonObject(with: textPrepared.httpBody ?? Data())) as? [String: Any]
            check("B9 when.hasImages:false matches a text-only message",
                  (textBody?["text_mode"] as? NSNumber)?.boolValue == true
                  && textBody?["image_mode"] == nil,
                  "body=\(String(describing: textBody))")

            // =============================================================
            // C. P1 — instance transform methods + ctx shape
            // =============================================================
            let transformSource = """
            class Transform extends AnthropicProvider {
              static id = 'com.example.transform';
              static format = 'anthropic';
              static api = 1;
              url(url, ctx) { return url.replace('api.example.test', ctx.config.host); }
              params(p, ctx) { p.temperature = ctx.config.temp; delete p.store; return p; }
              messages(m, ctx) { return m.map(x => ({ role: x.role, content: String(x.content).toUpperCase() })); }
              tools(t, ctx) { return t.filter(x => x.name !== 'blocked'); }
              system(s, ctx) { return s + ' / sys'; }
              headers(h, ctx) { h['X-Transform'] = 'yes'; return h; }
              auth(ctx) { return { headers: { 'x-api-key': ctx.config.apiKey }, query: { v: '2' }, expiresAt: 999 }; }
            }
            registerProvider(Transform);
            """
            let transform = try runtime.install(source: transformSource, name: "transform")
            runtime.setAssociated(transform.id, providerId: "transform", associated: true)
            let transformKey = "modelProviderDefinition.config.\(transform.id)"
            configKeysToClean.append(transformKey)
            configKeysToClean.append("modelProviderDefinition.config.com.example.transform")
            UserDefaults.standard.set(["host": "relay.test:8443", "temp": "0.25", "apiKey": "SECRETKEY123"],
                                      forKey: transformKey)
            var transformRequest = URLRequest(url: baseURL)
            transformRequest.httpMethod = "POST"
            transformRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            transformRequest.httpBody = Data("""
            {"model":"claude-x","store":true,"max_tokens":10,"system":"S",
             "messages":[{"role":"user","content":"hi"}],
             "tools":[{"name":"ok"},{"name":"blocked"}]}
            """.utf8)
            let transformed = try runtime.prepare(transformRequest, providerId: "transform")
            let transformedBody = (try? JSONSerialization.jsonObject(with: transformed.httpBody ?? Data())) as? [String: Any]
            check("C1 url(url, ctx) rewrites the endpoint",
                  transformed.url?.absoluteString.hasPrefix("https://relay.test:8443") == true,
                  "url=\(transformed.url?.absoluteString ?? "nil")")
            check("C2 params(params, ctx) edits non-message body fields",
                  (((transformedBody?["temperature"] as? NSNumber)?.doubleValue == 0.25)
                    || ((transformedBody?["temperature"] as? String).flatMap { Double($0) } == 0.25))
                  && transformedBody?["store"] == nil
                  && (transformedBody?["max_tokens"] as? NSNumber)?.intValue == 10,
                  "body=\(String(describing: transformedBody))")
            check("C3 messages() rewrites the message list",
                  ((transformedBody?["messages"] as? [[String: Any]])?.first?["content"] as? String) == "HI",
                  "messages=\(String(describing: transformedBody?["messages"]))")
            check("C4 tools() filters the tool list",
                  ((transformedBody?["tools"] as? [[String: Any]])?.map { $0["name"] as? String } ?? []).compactMap { $0 } == ["ok"],
                  "tools=\(String(describing: transformedBody?["tools"]))")
            check("C5 system() rewrites the system prompt",
                  (transformedBody?["system"] as? String) == "S / sys",
                  "system=\(String(describing: transformedBody?["system"]))")
            check("C6 headers() + auth() merge headers and query",
                  transformed.value(forHTTPHeaderField: "X-Transform") == "yes"
                  && transformed.value(forHTTPHeaderField: "x-api-key") == "SECRETKEY123"
                  && transformed.url?.absoluteString.contains("v=2") == true,
                  "headers=\(String(describing: transformed.allHTTPHeaderFields)) url=\(transformed.url?.absoluteString ?? "nil")")

            // C7: a class without transform methods must leave the request untouched.
            let bareSource = """
            class Bare extends OpenAIProvider { static id = 'com.example.bare'; static api = 1; }
            registerProvider(Bare);
            """
            let bare = try runtime.install(source: bareSource, name: "bare")
            runtime.setAssociated(bare.id, providerId: "bare", associated: true)
            let barePrepared = try runtime.prepare(baseRequest, providerId: "bare")
            check("C7 class without transform methods leaves the request untouched",
                  barePrepared.url?.absoluteString == baseRequest.url?.absoluteString
                  && barePrepared.httpBody == baseRequest.httpBody,
                  "url=\(barePrepared.url?.absoluteString ?? "nil")")

            // =============================================================
            // D. P1 — host.fetch official response shape
            // =============================================================
            // D1: host.fetch exposes status/ok/headers as properties and text as
            // a property (official recipe: "properties, not functions").
            runtime.fetchHandler = { request, timeout in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json",
                                                              "X-Test": "1"])!
                return (Data("{\"data\":[{\"id\":\"m1\"}]}".utf8), response)
            }
            let hostFetchSource = """
            class HostFetch extends Provider {
              static id = 'com.example.hostfetch'; static format = 'openai-chat'; static api = 1;
              async models(ctx) {
                const res = await host.fetch('https://example.test/models', { signal: ctx.signal });
                if (!res.ok) throw new ProviderError({ status: res.status, body: await res.readText() });
                if (typeof res.text !== 'string') throw new Error('text must be a property');
                if (typeof res.json !== 'object') throw new Error('json must be a property');
                return res.json.data.map(m => ({ id: m.id, name: m.id }));
              }
            }
            registerProvider(HostFetch);
            """
            let hostFetch = try runtime.install(source: hostFetchSource, name: "host-fetch")
            runtime.setAssociated(hostFetch.id, providerId: "hostfetch", associated: true)
            let dynamicModels = try runtime.fetchDynamicModels(providerId: "hostfetch")
            check("D1 host.fetch official shape (status/ok/headers/text/json as properties) + models()",
                  dynamicModels.count == 1 && dynamicModels[0].models.map(\.id) == ["m1"],
                  "models=\(dynamicModels.map { $0.models.map(\.id) })")

            // D2: ProviderError carries status/body for a non-2xx response.
            runtime.fetchHandler = { request, _ in
                let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil,
                                               headerFields: [:])!
                return (Data("unauthorized".utf8), response)
            }
            do {
                _ = try runtime.fetchDynamicModels(providerId: "hostfetch")
                check("D2 ProviderError surfaces status/body on 401", false)
            } catch let error as NSError {
                check("D2 ProviderError surfaces status/body on 401",
                      error.domain == "ProviderDefinition" && error.localizedDescription.contains("401"),
                      "desc=\(error.localizedDescription)")
            }

            // D3: streaming host.fetch — lines()/events() iterate SSE.
            runtime.fetchHandler = { request, _ in
                let sse = """
                data: {"choices":[{"index":0,"delta":{"content":"Hel"}}]}

                data: {"choices":[{"index":0,"delta":{"content":"lo"}}]}

                data: [DONE]

                """
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "text/event-stream"])!
                return (Data(sse.utf8), response)
            }
            let sendSource = """
            class Streamer extends Provider {
              static id = 'com.example.streamer'; static format = 'openai-chat'; static api = 1;
              async *send(req, ctx) {
                const res = await host.fetch(ctx.config.baseURL + '/v1/chat/completions', {
                  headers: { Authorization: 'Bearer ' + ctx.config.apiKey },
                  body: req.body, stream: true, signal: ctx.signal,
                });
                if (!res.ok) throw new ProviderError({ status: res.status, body: await res.readText() });
                for await (const ev of res.events()) {
                  if (ev.data === '[DONE]') return;
                  yield JSON.parse(ev.data);
                }
              }
            }
            registerProvider(Streamer);
            """
            let streamer = try runtime.install(source: sendSource, name: "streamer")
            runtime.setAssociated(streamer.id, providerId: "streamer", associated: true)
            let streamerKey = "modelProviderDefinition.config.\(streamer.id)"
            configKeysToClean.append(streamerKey)
            configKeysToClean.append("modelProviderDefinition.config.com.example.streamer")
            UserDefaults.standard.set(["baseURL": "https://relay.test", "apiKey": "K"], forKey: streamerKey)
            var sendRequest = URLRequest(url: baseURL)
            sendRequest.httpMethod = "POST"
            sendRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            sendRequest.httpBody = Data("{\"model\":\"x\",\"stream\":true,\"messages\":[]}".utf8)
            let sendResult = try runtime.sendViaDefinition(providerId: "streamer", request: sendRequest, model: "x")
            let sendText = sendResult?.chunks.compactMap { chunk -> String? in
                guard let choices = chunk.objectValue?["choices"]?.arrayValue,
                      let first = choices.first?.objectValue,
                      let delta = first["delta"]?.objectValue else { return nil }
                return delta["content"]?.stringValue
            }.joined() ?? ""
            check("D3 Provider.send async generator yields chunks from host.fetch events()",
                  sendResult?.format == "openai-chat" && sendResult?.chunks.count == 2 && sendText == "Hello",
                  "format=\(sendResult?.format ?? "nil") chunks=\(sendResult?.chunks.count ?? -1) text=\(sendText)")

            // =============================================================
            // E. P2 — send() non-streaming and absent methods
            // =============================================================
            let singleSource = """
            class ChatOnly extends Provider {
              static id = 'com.example.chat-only';
              static name = 'Chat Only';
              static api = 1;
              static format = 'openai-chat';
              static capabilities = {
                tools: { web_search: { reason: 'it searches the web itself' } },
                imageInput: { reason: 'text only' },
                imageOutput: true,
                thinking: false,
              };
              models = [{ id: 'chat', capabilities: { imageInput: true } }];
              async *send(req, ctx) {
                yield { choices: [{ index: 0, delta: { content: 'Hello' }, finish_reason: 'stop' }] };
              }
            }
            registerProvider(ChatOnly);
            """
            let chatOnly = try runtime.install(source: singleSource, name: "chat-only")
            runtime.setAssociated(chatOnly.id, providerId: "chatonly", associated: true)
            let singleResult = try runtime.sendViaDefinition(providerId: "chatonly",
                                                             request: sendRequest, model: "chat")
            check("E1 send() single complete chunk returned for a non-streaming answer",
                  singleResult?.chunks.count == 1
                  && singleResult?.chunks.first?.objectValue?["choices"] != nil,
                  "chunks=\(singleResult?.chunks.count ?? -1)")
            check("E2 static capabilities + per-model capabilities normalized",
                  chatOnly.botCapabilities != nil
                  && chatOnly.botModels?.first?.capabilities != nil,
                  "caps=\(String(describing: chatOnly.botCapabilities))")

            // E3: a definition without send() must not claim to answer.
            let noSend = try runtime.install(source: """
            class NoSend extends OpenAIProvider { static id = 'com.example.nosend'; static api = 1; }
            registerProvider(NoSend);
            """, name: "no-send")
            runtime.setAssociated(noSend.id, providerId: "nosend", associated: true)
            let noSendResult = try runtime.sendViaDefinition(providerId: "nosend",
                                                             request: sendRequest, model: "m")
            check("E3 definition without send() returns nil (app performs the HTTP request)",
                  noSendResult == nil, "result=\(String(describing: noSendResult))")

            // E4: dynamic models() for a definition without it returns empty.
            let noModels = try runtime.fetchDynamicModels(providerId: "nosend")
            check("E4 models() absent contributes no dynamic models", noModels.isEmpty,
                  "count=\(noModels.count)")

            // =============================================================
            // F. P2 — capabilities downgrade
            // =============================================================
            let overrides = runtime.capabilityOverrides(for: chatOnly,
                                                        model: chatOnly.botModels?.first)
            check("F1 class-level capabilities deny tools.web_search with its reason",
                  overrides.disabledTools.contains("web_search")
                  && overrides.reasons["web_search"] == "it searches the web itself",
                  "overrides=\(overrides)")
            check("F2 imageInput denied, imageOutput allowed (only reductions)",
                  overrides.imageInputDenied == true && overrides.imageOutputDenied == false,
                  "imageInput=\(overrides.imageInputDenied) imageOutput=\(overrides.imageOutputDenied)")
            check("F3 thinking denied via `thinking: false`", overrides.thinkingDenied == true)
            check("F4 notAvailable lines carry the user-facing reason",
                  overrides.notAvailableLines().contains { $0.contains("web_search") && $0.contains("it searches the web itself") },
                  "lines=\(overrides.notAvailableLines())")
            let perProvider = runtime.capabilityOverrides(for: "chatonly")
            check("F5 capability overrides aggregate per provider/model",
                  perProvider["chat"]?.disabledTools.contains("web_search") == true,
                  "map=\(perProvider.keys)")

            // =============================================================
            // G. P3 — host.store / crypto / base64 / supports boundaries
            // =============================================================
            let hostSource = """
            class HostTools extends Provider {
              static id = 'com.example.hosttools'; static format = 'openai-chat'; static api = 1;
              async *send(req, ctx) {
                host.store.set('k', { n: 42 });
                const got = host.store.get('k');
                const digest = host.crypto.sha256('abc');
                const mac = host.crypto.hmacSHA256('msg', 'key');
                const b64 = host.base64.encode('hi');
                const back = host.base64.decode(b64);
                const uuid = host.uuid();
                const now = host.now();
                host.store.delete('k');
                yield { choices: [{ index: 0, delta: { content: JSON.stringify({
                  n: got && got.n, digest: digest, mac: mac, b64: b64, back: back,
                  uuid: uuid, nowIsNumber: typeof now === 'number',
                  supportsFetch: host.supports('host.fetch'),
                  supportsBrowser: host.supports('browser'),
                  missing: host.store.get('k') === undefined,
                }) }, finish_reason: 'stop' }] };
              }
            }
            registerProvider(HostTools);
            """
            let hostTools = try runtime.install(source: hostSource, name: "host-tools")
            runtime.setAssociated(hostTools.id, providerId: "hosttools", associated: true)
            storeKeysToClean.append("modelProviderDefinition.store.\(hostTools.id).k")
            let hostResult = try runtime.sendViaDefinition(providerId: "hosttools",
                                                           request: sendRequest, model: "m")
            let payloadText = hostResult?.chunks.first?.objectValue?["choices"]?.arrayValue?
                .first?.objectValue?["delta"]?.objectValue?["content"]?.stringValue ?? ""
            let payload = (try? JSONSerialization.jsonObject(with: Data(payloadText.utf8))) as? [String: Any]
            check("G1 host.store round-trips a structured value",
                  (payload?["n"] as? NSNumber)?.intValue == 42, payloadText)
            check("G2 host.store delete + missing returns undefined",
                  (payload?["missing"] as? NSNumber)?.boolValue == true, payloadText)
            check("G3 host.crypto.sha256 produces the SHA-256 of 'abc'",
                  (payload?["digest"] as? String) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                  String(describing: payload?["digest"]))
            check("G4 host.crypto.hmacSHA256 produces a 64-char hex digest",
                  (payload?["mac"] as? String)?.count == 64, String(describing: payload?["mac"]))
            check("G5 host.base64 encode/decode round-trip",
                  (payload?["b64"] as? String) == "aGk=" && (payload?["back"] as? String) == "hi", payloadText)
            check("G6 host.uuid / host.now return usable values",
                  (payload?["uuid"] as? String)?.count == 36
                  && (payload?["nowIsNumber"] as? NSNumber)?.boolValue == true, payloadText)
            check("G7 host.supports is honest: fetch true, browser false (no fake success)",
                  (payload?["supportsFetch"] as? NSNumber)?.boolValue == true
                  && (payload?["supportsBrowser"] as? NSNumber)?.boolValue == false, payloadText)

            // =============================================================
            // H. Legacy contract preserved
            // =============================================================
            runtime.fetchHandler = { request, _ in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json"])!
                return (Data("{\"value\":\"ok\"}".utf8), response)
            }
            let legacySource = """
            async function onRequest(request) {
              var r = await fetch('https://example.test/fetch', {method:'POST', body:'ping'});
              var j = await r.json();
              return {headers: {'X-Legacy': String(j.value) + ':' + String(r.status)}};
            }
            """
            let legacy = try runtime.install(source: legacySource, name: "legacy-fetch")
            runtime.setAssociated(legacy.id, providerId: "legacy", associated: true)
            let legacyPrepared = try runtime.prepare(baseRequest, providerId: "legacy")
            check("H1 legacy async onRequest + await fetch(...).json() unchanged",
                  legacyPrepared.value(forHTTPHeaderField: "X-Legacy") == "ok:200",
                  "legacy=\(legacyPrepared.value(forHTTPHeaderField: "X-Legacy") ?? "nil")")

            let legacyRules = try runtime.install(source: """
            class LegacyBot extends OpenAIResponsesProvider {
              static id = 'com.example.legacy'; static api = 1;
              static fields = [{ key: 'region', type: 'text', label: 'Region' }];
              models = [{ id: 'legacy-model', name: 'Legacy' }];
              rules = [{ when: { model: 'legacy-*' }, default: { temperature: 0.2 } }];
              headers(headers, ctx) { headers['X-Region'] = ctx.config.region || ''; return headers; }
            }
            registerProvider(LegacyBot);
            """, name: "legacy-bot")
            check("H2 legacy R19.5 Bot metadata extraction still works",
                  legacyRules.botProviderId == "com.example.legacy"
                  && legacyRules.botFieldsSummary == "region"
                  && legacyRules.botModelsSummary == "legacy-model"
                  && legacyRules.botRulesCount == 1,
                  "fields=\(legacyRules.botFieldsSummary ?? "nil") models=\(legacyRules.botModelsSummary ?? "nil")")
            runtime.setAssociated(legacyRules.id, providerId: "legacybot", associated: true)
            let legacyKey = "modelProviderDefinition.config.\(legacyRules.id)"
            configKeysToClean.append(legacyKey)
            configKeysToClean.append("modelProviderDefinition.config.com.example.legacy")
            UserDefaults.standard.set(["region": "eu-west"], forKey: legacyKey)
            var legacyBotRequest = URLRequest(url: baseURL)
            legacyBotRequest.httpMethod = "POST"
            legacyBotRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            legacyBotRequest.httpBody = Data("{\"model\":\"legacy-model\",\"messages\":[]}".utf8)
            let legacyBotPrepared = try runtime.prepare(legacyBotRequest, providerId: "legacybot")
            let legacyBotBody = (try? JSONSerialization.jsonObject(with: legacyBotPrepared.httpBody ?? Data())) as? [String: Any]
            check("H3 legacy headers(ctx.config) + declarative rules still apply",
                  legacyBotPrepared.value(forHTTPHeaderField: "X-Region") == "eu-west"
                  && (legacyBotBody?["temperature"] as? NSNumber)?.doubleValue == 0.2,
                  "region=\(legacyBotPrepared.value(forHTTPHeaderField: "X-Region") ?? "nil") body=\(String(describing: legacyBotBody))")
            let legacyModels = runtime.botModels(for: "legacybot")
            check("H4 legacy static models still surface to the model list",
                  legacyModels.map(\.id) == ["legacy-model"], "models=\(legacyModels.map(\.id))")

            // H5: timeout still applies to an official infinite loop in send().
            let hangSource = """
            class Hang extends Provider {
              static id = 'com.example.hang'; static format = 'openai-chat'; static api = 1;
              async *send(req, ctx) { while (true) {} yield { choices: [] }; }
            }
            registerProvider(Hang);
            """
            let hang = try runtime.install(source: hangSource, name: "hang")
            runtime.setAssociated(hang.id, providerId: "hang", associated: true)
            let hangStart = Date()
            do {
                _ = try runtime.sendViaDefinition(providerId: "hang", request: sendRequest, model: "m")
                check("H5 official send() infinite loop is interrupted", false)
            } catch let error as NSError {
                let ms = Date().timeIntervalSince(hangStart) * 1000
                check("H5 official send() infinite loop times out with code 7",
                      error.domain == "ProviderDefinition" && error.code == 7 && ms < 4_000,
                      "code=\(error.code) ms=\(ms)")
            }

        } catch {
            check("harness unexpected error", false, String(describing: error))
        }

        if failures > 0 {
            print("R197BotOfficialCompatTests FAILED (\(failures)/\(checks))")
            exit(1)
        }
        print("R197BotOfficialCompatTests passed (\(checks) checks)")
    }
}
