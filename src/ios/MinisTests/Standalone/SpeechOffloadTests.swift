#!/usr/bin/env swift
// No recording, permissions, requests or credentials. Compile and exercise the
// command's production engine resolver, then check the iOS bridge connections.
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
}
func check(_ message: String, _ passed: Bool) {
    print("\(passed ? "PASS" : "FAIL") \(message)")
    if !passed { exit(1) }
}
let command = try source("NativeOffloads/SpeechOffload.m")
let bridge = try source("Providers/Voice/VoiceProviderResolver.swift")
let session = try source("Providers/Voice/AudioSessionCoordinator.swift")
let policy = command.components(separatedBy: "// Foundation-free policy, also exercised directly by the standalone test.\n").last!
    .components(separatedBy: "static int cmd_transcribe(").first!
let harness = "#include <stdbool.h>\n#include <assert.h>\n" + policy + """
int main(void) {
    for (int auth = 0; auth < 2; ++auth) for (int available = 0; available < 2; ++available) {
        assert(speech_route(true, false, true, auth, available) == SpeechDeny);
        assert(speech_route(true, false, false, auth, available) == SpeechProvider);
        assert(speech_route(false, false, false, auth, available) == (auth && available ? SpeechSystem : SpeechDeny));
        assert(speech_route(false, true, true, auth, available) == (auth && available ? SpeechSystem : SpeechDeny));
        assert(speech_route(false, true, false, auth, available) == (!auth ? SpeechDeny : available ? SpeechSystem : SpeechProvider));
    }
    return 0;
}
"""
let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }
let code = folder.appendingPathComponent("route.c"), executable = folder.appendingPathComponent("route")
try harness.write(to: code, atomically: true, encoding: .utf8)
func run(_ tool: String, _ arguments: [String]) throws -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = arguments
    try p.run()
    p.waitUntilExit()
    return p.terminationStatus == 0
}
check("compile production speech routing", try run("/usr/bin/xcrun", ["clang", code.path, "-o", executable.path]))
check("twenty authorization, availability and local-only combinations", try run(executable.path, []))
check("default system and explicit on-device requirement", command.contains("engine = @\"system\"")
      && command.contains("request.requiresOnDeviceRecognition = YES") && command.contains("engineFlags > 1"))
check("microphone authorization and audio validation precede capture", command.contains("AVAudioSessionRecordPermissionGranted")
      && command.contains("tracksWithMediaType:AVMediaTypeAudio") && command.contains("NSURLIsRegularFileKey"))
check("status avoids self-deadlock and transcribe requires a worker", command.contains("if (NSThread.isMainThread) model =")
      && command.contains("if (NSThread.isMainThread) return speech_error"))
check("stop is scoped to the guest, not a global kill", command.contains("current->pending & ~current->blocked")
      && command.contains("sigset_has(pending, SIGKILL_)") && !command.contains("dispatch_after("))
check("all entry paths tear down capture, recognition and temporary audio", command.contains("[job finish]")
      && command.contains("[self.engine.inputNode removeTapOnBus:0]") && command.contains("[self.recognition cancel]")
      && command.contains("[self.recorder stop]") && command.contains("removeItemAtURL:self.recordingURL"))
check("command releases only its own microphone intent", session.contains("case .capture, .commandCapture:")
      && bridge.contains("!coordinator.isCapturing") && bridge.contains("AudioSessionCoordinator.shared.end(.commandCapture)"))
check("explicit configured input only, upload cancellable and no raw provider errors", bridge.contains("VoiceProviderResolver.resolvedInputEntry()?.id == self.entry.id")
      && bridge.contains("guard !progress.isCancelled, !Task.isCancelled") && bridge.contains("job.cancel()")
      && bridge.contains("self.provider.transcribe(request)") && bridge.contains("32000 * 600 - offset")
      && !bridge.components(separatedBy: "class MinisSpeechProviderBridge").last!.contains("error.localizedDescription"))
