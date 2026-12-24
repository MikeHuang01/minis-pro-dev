import Foundation
import JavaScriptCore

/// Executable R19.5 PROV-SAFETY / hooks harness. Compile with the shipping
/// runtime so no UIKit simulator is required:
///   swiftc src/ios/Providers/ProviderDefinitionRuntime.swift \
///     src/ios/MinisTests/Standalone/R195ProviderDefinitionRuntimeTests.swift \
///     -o /tmp/r195-provider-runtime && /tmp/r195-provider-runtime
/// The repository's standalone shell list is owned by lead; this file is not
/// registered by provider-fix (no scripts edits in this task).
@main
struct R195ProviderDefinitionRuntimeHarness {
    static func main() {
        var failures = 0
        func check(_ label: String, _ ok: Bool, _ detail: String = "") {
            if ok {
                print("PASS \(label)")
            } else {
                print("FAIL \(label)\(detail.isEmpty ? "" : " — \(detail)")")
                failures += 1
            }
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r195-provider-def-\(UUID().uuidString)", isDirectory: true)
        let previousEnabled = UserDefaults.standard.object(forKey: "modelProviderDefinitions.enabled") as? Bool
        var botConfigKeyToClean: String?
        defer {
            if let previousEnabled {
                UserDefaults.standard.set(previousEnabled, forKey: "modelProviderDefinitions.enabled")
            } else {
                UserDefaults.standard.removeObject(forKey: "modelProviderDefinitions.enabled")
            }
            if let botConfigKeyToClean { UserDefaults.standard.removeObject(forKey: botConfigKeyToClean) }
            try? fm.removeItem(at: root)
        }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let runtime = ProviderDefinitionRuntime(directory: root.appendingPathComponent("ProviderDefinitions", isDirectory: true))
            runtime.isEnabled = true
            let baseURL = URL(string: "https://api.example.test/v1/chat")!
            var baseRequest = URLRequest(url: baseURL)
            baseRequest.httpMethod = "POST"
            baseRequest.httpBody = Data("hello".utf8)
            baseRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            baseRequest.setValue("Bearer TOPSECRETTOKEN123", forHTTPHeaderField: "Authorization")

            // 1. install compiles a function body without running top-level code.
            let topLoop = "while(true){}\nfunction onRequest(request){ return request; }\n"
            let started = Date()
            let topDef = try runtime.install(source: topLoop, name: "top-loop")
            let installMS = Date().timeIntervalSince(started) * 1000
            check("install accepts valid body with top-level while(true) without running it",
                  installMS < 800 && fm.fileExists(atPath: root.appendingPathComponent("ProviderDefinitions/\(topDef.fileName)").path),
                  "took \(installMS) ms")
            do {
                _ = try runtime.install(source: "function onRequest( {", name: "bad-syntax")
                check("syntax error is rejected", false)
            } catch let error as NSError {
                check("syntax error throws ProviderDefinition code 1",
                      error.domain == "ProviderDefinition" && error.code == 1, "code=\(error.code)")
            }

            // 2. while(true) in onRequest is interrupted by the JS tick + worker deadline.
            let loopDef = try runtime.install(source: "function onRequest(request){ while(true){} }", name: "infinite-loop")
            runtime.setAssociated(loopDef.id, providerId: "hang", associated: true)
            let timeoutStart = Date()
            do {
                _ = try runtime.prepare(baseRequest, providerId: "hang")
                check("onRequest while(true) must throw timeout", false)
            } catch let error as NSError {
                let ms = Date().timeIntervalSince(timeoutStart) * 1000
                check("onRequest while(true) throws ProviderDefinition code 7 within bound",
                      error.domain == "ProviderDefinition" && error.code == 7 && ms < 3_500,
                      "code=\(error.code) ms=\(ms) desc=\(error.localizedDescription)")
            }
            // The tick returns false instead of throwing, so a user try/catch
            // cannot swallow the deadline and keep looping.
            let caughtLoopDef = try runtime.install(
                source: "function onRequest(request){ try { while(true){} } catch(e) {} return request; }",
                name: "infinite-loop-caught")
            runtime.setAssociated(caughtLoopDef.id, providerId: "hang-caught", associated: true)
            let caughtStart = Date()
            do {
                _ = try runtime.prepare(baseRequest, providerId: "hang-caught")
                check("try/catch-wrapped while(true) must still timeout", false)
            } catch let error as NSError {
                let ms = Date().timeIntervalSince(caughtStart) * 1000
                check("try/catch cannot swallow non-throwing deadline tick",
                      error.domain == "ProviderDefinition" && error.code == 7 && ms < 3_500,
                      "code=\(error.code) ms=\(ms)")
            }

            // 3. After a timed-out worker, a later request/definition still runs promptly.
            let goodSource = "function onRequest(request){ var h=request.headers||{}; h['X-Added']='yes'; return {headers:h}; }"
            let goodDef = try runtime.install(source: goodSource, name: "good-request")
            runtime.setAssociated(goodDef.id, providerId: "ok", associated: true)
            let okStart = Date()
            let okRequest = try runtime.prepare(baseRequest, providerId: "ok")
            let okMS = Date().timeIntervalSince(okStart) * 1000
            check("subsequent request works after timeout",
                  okRequest.value(forHTTPHeaderField: "X-Added") == "yes" && okMS < 1_000,
                  "ms=\(okMS)")

            // 4. Multiple enabled linked definitions chain in installation order.
            let chainA = "function onRequest(request){ var h=request.headers||{}; h['X-Chain']='1'; return {headers:h, body:(request.body||'')+'A'}; }"
            let chainB = "function onRequest(request){ var h=request.headers||{}; h['X-Chain']=String(h['X-Chain']||'')+'2'; return {headers:h, body:(request.body||'')+'B'}; }"
            let first = try runtime.install(source: chainA, name: "chain-A")
            let second = try runtime.install(source: chainB, name: "chain-B")
            runtime.setAssociated(first.id, providerId: "chain", associated: true)
            runtime.setAssociated(second.id, providerId: "chain", associated: true)
            let chained = try runtime.prepare(baseRequest, providerId: "chain")
            let chainedBody = chained.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            check("multiple definitions run as ordered request chain",
                  chained.value(forHTTPHeaderField: "X-Chain") == "12" && chainedBody == "helloAB",
                  "chain=\(chained.value(forHTTPHeaderField: "X-Chain") ?? "nil") body=\(chainedBody)")

            // 5. A throwing stage aborts the chain with code 4 (no silent bypass).
            let abortSource = "function onRequest(request){ throw new Error('chain abort'); }"
            let abortDef = try runtime.install(source: abortSource, name: "chain-abort")
            let abortFirst = try runtime.install(source: "function onRequest(request){ var h=request.headers||{}; h['X-BeforeAbort']='1'; return {headers:h}; }", name: "chain-before-abort")
            runtime.setAssociated(abortFirst.id, providerId: "abort", associated: true)
            runtime.setAssociated(abortDef.id, providerId: "abort", associated: true)
            do {
                _ = try runtime.prepare(baseRequest, providerId: "abort")
                check("throwing stage aborts chain", false)
            } catch let error as NSError {
                check("throwing stage aborts chain with code 4",
                      error.domain == "ProviderDefinition" && error.code == 4, "code=\(error.code)")
            }

            // 6. Non-streaming onResponse rewrites status/headers/body.
            let responseSource = """
            function onRequest(request){ return request; }
            function onResponse(response){
              var obj = JSON.parse(response.body || '{}');
              obj.rewritten = true;
              return {status: 201, headers: {'X-Def': 'yes', 'Content-Type': 'application/json'}, body: JSON.stringify(obj)};
            }
            """
            let responseDef = try runtime.install(source: responseSource, name: "response-rewrite")
            runtime.setAssociated(responseDef.id, providerId: "resp", associated: true)
            let mutation = try runtime.transformResponse(
                providerId: "resp", request: baseRequest, url: baseURL, statusCode: 200,
                headers: ["Content-Type": "application/json"], body: Data("{\"a\":1}".utf8))
            let mutatedBody = String(data: mutation.body, encoding: .utf8) ?? ""
            check("onResponse rewrites status/headers/body",
                  mutation.statusCode == 201 && mutation.headers["X-Def"] == "yes" && mutatedBody.contains("\"rewritten\":true"),
                  "status=\(mutation.statusCode) headers=\(mutation.headers) body=\(mutatedBody)")

            // 7. Streaming onStreamEvent rewrites live SSE lines and passes others through.
            let streamSource = """
            function onRequest(request){ return request; }
            function onStreamEvent(event){
              if (event.line.indexOf('OLD') >= 0) return event.line.replace('OLD', 'NEW');
              return null;
            }
            """
            let streamDef = try runtime.install(source: streamSource, name: "stream-rewrite")
            runtime.setAssociated(streamDef.id, providerId: "stream", associated: true)
            let session = try runtime.makeStreamSession(
                providerId: "stream", request: baseRequest, statusCode: 200,
                headers: ["Content-Type": "text/event-stream"])
            if let session {
                let line = try session.transform(line: "data: OLD")
                let data = try session.transformData(Data("data: OLD\n\ndata: KEEP\n".utf8))
                let dataString = String(decoding: data, as: UTF8.self)
                let tail = try session.finish()
                check("onStreamEvent rewrites matched SSE line and keeps others",
                      line == "data: NEW" && dataString.contains("data: NEW") && dataString.contains("data: KEEP")
                      && dataString.contains("data: OLD") == false && tail.isEmpty,
                      "line=\(line) data=\(dataString) tail=\(tail.count)")
            } else {
                check("makeStreamSession returns active session", false)
            }

            // 8. Host fetch is Promise/await capable and injectable for CI (no network).
            runtime.fetchHandler = { request, timeout in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json"])!
                if request.httpMethod != "POST" || request.value(forHTTPHeaderField: "X-Fetch") != "1"
                    || String(data: request.httpBody ?? Data(), encoding: .utf8) != "ping" || timeout <= 0 {
                    return (Data("{\"value\":\"bridge-request-mismatch\"}".utf8), response)
                }
                return (Data("{\"value\":\"ok\"}".utf8), response)
            }
            let fetchSource = """
            async function onRequest(request){
              var r = await fetch('https://example.test/fetch', {method:'POST', headers:{'X-Fetch':'1'}, body:'ping'});
              var j = await r.json();
              return {headers: {'X-Fetch-Result': String(j.value || '') + ':' + String(r.status)}};
            }
            """
            let fetchDef = try runtime.install(source: fetchSource, name: "async-fetch")
            runtime.setAssociated(fetchDef.id, providerId: "fetch", associated: true)
            let fetched = try runtime.prepare(baseRequest, providerId: "fetch")
            check("async onRequest + await fetch resolves host bridge",
                  fetched.value(forHTTPHeaderField: "X-Fetch-Result") == "ok:200",
                  "result=\(fetched.value(forHTTPHeaderField: "X-Fetch-Result") ?? "nil")")

            // 8b. Bot class-style definitions: metadata extraction + headers shim.
            let botSource = """
            class MyProvider extends OpenAIResponsesProvider {
              static id = 'com.example.adjust';
              static name = 'My Provider';
              static version = '1.0.0';
              static api = 1;
              static fields = [
                { key: 'apiKey', type: 'secret', label: 'API Key' },
                { key: 'region', type: 'select', label: 'Region' }
              ];
              models = [{ id: 'my-model', name: 'My Model' }];
              rules = [{ when: { model: 'my-*' }, default: { temperature: 0.2 } }];
              headers(headers, ctx) {
                headers['X-Region'] = ctx.config.region || '';
                return headers;
              }
            }
            registerProvider(MyProvider);
            """
            let botDef = try runtime.install(source: botSource, name: "file-bot")
            check("Bot class install extracts metadata without executing top-level code",
                  botDef.name == "My Provider" && botDef.version == "1.0.0"
                  && botDef.botProviderId == "com.example.adjust"
                  && botDef.botClassName == "MyProvider"
                  && botDef.botBaseClass == "OpenAIResponsesProvider"
                  && botDef.botAPIVersion == 1
                  && botDef.botFieldsSummary == "apiKey, region"
                  && botDef.botModelsSummary == "my-model"
                  && botDef.botRulesCount == 1,
                  "name=\(botDef.name) version=\(botDef.version) id=\(botDef.botProviderId ?? "nil") fields=\(botDef.botFieldsSummary ?? "nil")")
            runtime.setAssociated(botDef.id, providerId: "bot", associated: true)
            let botConfigKey = "modelProviderDefinition.config.\(botDef.id)"
            botConfigKeyToClean = botConfigKey
            UserDefaults.standard.set(["region": "eu-west", "apiKey": "botKEY123"], forKey: botConfigKey)
            let botStart = Date()
            let botRequest = try runtime.prepare(baseRequest, providerId: "bot")
            let botMS = Date().timeIntervalSince(botStart) * 1000
            check("Bot headers(headers, ctx) runs with ctx.config and keeps flat hooks usable",
                  botRequest.value(forHTTPHeaderField: "X-Region") == "eu-west"
                  && botRequest.value(forHTTPHeaderField: "Authorization") == "Bearer TOPSECRETTOKEN123"
                  && botMS < 1_000, "region=\(botRequest.value(forHTTPHeaderField: "X-Region") ?? "nil") ms=\(botMS)")
            UserDefaults.standard.removeObject(forKey: botConfigKey)
            botConfigKeyToClean = nil

            // 9. Log/trace redaction covers headers + URL query values.
            let redactSource = "function onRequest(request){ console.log(request.headers['Authorization']); console.log(request.url); return request; }"
            let redactDef = try runtime.install(source: redactSource, name: "redaction")
            runtime.setAssociated(redactDef.id, providerId: "red", associated: true)
            runtime.setLogging(providerId: "red", logs: true)
            var redRequest = baseRequest
            redRequest.url = URL(string: "https://api.example.test/v1/chat?api_key=QUERYSECRET123&x=1")!
            _ = try runtime.prepare(redRequest, providerId: "red")
            let redLogs = runtime.entries.filter { $0.providerId == "red" }.map(\.message).joined(separator: "\n")
            check("log/trace redacts bearer header and URL query secret",
                  redLogs.contains("***") && !redLogs.contains("TOPSECRETTOKEN123")
                  && !redLogs.contains("QUERYSECRET123"), "logs=\(redLogs.prefix(200))")
        } catch {
            check("harness unexpected error", false, String(describing: error))
        }
        if failures > 0 {
            print("R195ProviderDefinitionRuntimeTests FAILED (\(failures))")
            exit(1)
        }
        print("R195ProviderDefinitionRuntimeTests passed")
    }
}
