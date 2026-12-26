import Foundation
import JavaScriptCore

// Compile with ProviderDefinitionRuntime.swift on macOS. No network or vendor account.
@main
struct R198DefinitionLifecycleTests {
    enum Failed: Error { case check(String) }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let provider = UUID().uuidString
        let runtime = ProviderDefinitionRuntime(directory: root)
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "modelProviderDefinitions.enabled")
        defer {
            defaults.set(previous, forKey: "modelProviderDefinitions.enabled")
            defaults.removeObject(forKey: "modelProviderDefinitions.dynamicModels.v2." + provider)
            try? FileManager.default.removeItem(at: root)
        }
        var count = 0
        func check(_ ok: Bool, _ label: String) throws {
            guard ok else { throw Failed.check(label) }
            count += 1
            print("PASS \(label)")
        }
        runtime.isEnabled = true
        let first = try runtime.install(source: """
        class MeterA extends Provider {
          static id = 'test.example.meter-a';
          static name = 'Meter A';
          static api = 1;
          static version = '1.0.0';
          static format = 'openai-chat';
          static capabilities = { imageInput: false };
          async models(ctx) {
            return [{id: 'dynamic-only', capabilities: {tools:{web_search:false}}}, {id:'plain'}];
          }
        }
        registerProvider(MeterA);
        """)
        let second = try runtime.install(source: """
        class MeterB extends Provider {
          static id = 'test.example.meter-b';
          static name = 'Meter B';
          static api = 1;
          static version = '2.0.0';
          static format = 'openai-chat';
          async models(ctx) { return [{id:'replacement', capabilities:{tools:false}}]; }
        }
        registerProvider(MeterB);
        """)
        runtime.setAssociated(first.id, providerId: provider, associated: true)
        guard let pending = try runtime.prepareDynamicModels(providerId: provider) else { throw Failed.check("missing initial stage") }
        try check(runtime.botModels(for: provider).isEmpty, "staging never publishes models")
        try check(runtime.commitDynamicModels(pending), "commit on unchanged scope")
        try check(!runtime.commitDynamicModels(pending), "same stage cannot commit twice")
        let caps = runtime.effectiveCapabilityOverrides(forProvider: provider, modelId: "dynamic-only")
        try check(caps.imageInputDenied && caps.disabledTools.contains("web_search"), "class plus dynamic per-model capabilities")
        try check(!runtime.effectiveCapabilityOverrides(forProvider: provider, modelId: "plain").disabledTools.contains("web_search"), "no per-model bleed")
        guard let late = try runtime.prepareDynamicModels(providerId: provider) else { throw Failed.check("missing stale stage") }
        runtime.isEnabled = false
        try check(runtime.effectiveCapabilityOverrides(forProvider: provider, modelId: "dynamic-only").isEmpty, "global off exposes no restrictions")
        try check(runtime.botModels(for: provider).isEmpty && !runtime.commitDynamicModels(late), "global off blocks result and catalog")
        runtime.isEnabled = true
        runtime.setAssociated(first.id, providerId: provider, associated: false)
        runtime.setAssociated(second.id, providerId: provider, associated: true)
        try check(runtime.botModels(for: provider).isEmpty, "no A cache under B")
        try check(!runtime.commitDynamicModels(late), "late A commit rejected under B")
        _ = try runtime.fetchDynamicModels(providerId: provider)
        try check(runtime.botModels(for: provider).map(\.id) == ["replacement"], "B list replaces A")
        try check(runtime.effectiveCapabilityOverrides(forProvider: provider, modelId: "replacement").disablesAllTools, "dynamic tools false")
        guard let stale = try runtime.prepareDynamicModels(providerId: provider),
              let current = try runtime.prepareDynamicModels(providerId: provider) else { throw Failed.check("missing competing stages") }
        try check(runtime.commitDynamicModels(current) && !runtime.commitDynamicModels(stale), "new generation wins")
        runtime.setDefinitionEnabled(second.id, enabled: false)
        runtime.setDefinitionEnabled(second.id, enabled: true)
        try check(!runtime.commitDynamicModels(current) && runtime.botModels(for: provider).isEmpty, "disable/enable invalidates in-flight and cached models")
        _ = try runtime.fetchDynamicModels(providerId: provider)
        runtime.remove(second.id)
        runtime.setAssociated(first.id, providerId: provider, associated: true)
        try check(runtime.botModels(for: provider).isEmpty, "removed definition cannot seed another definition")
        print("R198DefinitionLifecycleTests passed: \(count) checks")
    }
}
