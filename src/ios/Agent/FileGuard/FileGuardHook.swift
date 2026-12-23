//
//  FileGuardHook.swift
//  MinisApp
//
//  [FEAT-minis-fileguard] Objective-C visible entry point for the iSH delete
//  guard hook. FileGuardBridge.m (C trampoline) calls this synchronously from
//  an iSH worker thread; it must stay a plain class method on an NSObject so
//  the generated Minis-Swift.h exposes it without any bridging-header import.
//
//  Kept deliberately thin: translate the C arguments into a FileGuardRequest
//  and hand it to FileDeletionGuard, which owns all of the rules and state.
//

import Foundation

@objc(FileGuardHook)
final class FileGuardHook: NSObject {

    /// Returns true to allow the filesystem operation, false to refuse it.
    /// Blocks while the user is asked (on the guest thread; see
    /// FileDeletionGuard.evaluate).
    @objc static func evaluate(guestPath: String,
                               hostPath: String,
                               op: Int,
                               isDirectory: Bool,
                               fsContext: UInt64) -> Bool {
        guard let operation = FileGuardOperation(rawValue: op) else {
            return true   // unknown op: never block a path we do not understand
        }
        FileDeletionGuard.shared.noteHookCall()
        let request = FileGuardRequest(
            op: operation,
            guestPath: guestPath,
            hostPath: hostPath,
            isDirectory: isDirectory,
            fsContext: fsContext,
            sessionId: FileDeletionGuard.shared.sessionId(forFsContext: fsContext),
            commandId: FileDeletionGuard.shared.commandId(forFsContext: fsContext))
        return FileDeletionGuard.shared.evaluate(request)
    }
}
