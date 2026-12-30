"""Exercise production boot fanout on macOS, without starting an iSH kernel."""
from pathlib import Path
import subprocess
import tempfile

ios = Path(__file__).resolve().parents[2] / 'src/ios'
manager = (ios / 'iSH/RootfsManager.swift').read_text(encoding='utf-8')
start = manager.index('    func currentRootIdentity()')
identity = manager[start:manager.index('\n    }', start)+6]
fixture = '''import Foundation
struct AppLogger {
    init(category: String) {}
    func warning(_ s: String) {}
    func info(_ s: String) {}
}
enum R20UIStrings { static func text(_ zh: String, _ en: String) -> String { en } }
final class RootfsManager {
    static let shared = RootfsManager()
    var didResetWhileBooted = false
    let rootfsPath = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    var dataPath: URL { rootfsPath.appendingPathComponent("data") }
    var archTagPath: URL { rootfsPath.appendingPathComponent("arch") }
''' + identity + '''
}
@main struct Exercise {
    static func request(_ work: @escaping () -> KernelBootOutcome) async -> KernelBootOutcome {
        await withCheckedContinuation { c in
            KernelBootThread.perform(work: work) { c.resume(returning: $0) }
        }
    }
    static func main() async throws {
        let r = RootfsManager.shared
        let meta = r.rootfsPath.appendingPathComponent("meta.db")
        let data = Data([1, 2])
        try FileManager.default.createDirectory(at: r.dataPath, withIntermediateDirectories: true)
        try data.write(to: r.archTagPath)
        try data.write(to: meta)
        guard case .retryable = await request({ .retryable("maintenance") }) else { fatalError() }
        let mode = CommandLine.arguments[2]
        if mode == "unverified" { try FileManager.default.removeItem(at: meta) }
        let first = await request { .booted }
        if mode == "unverified" {
            guard case .failed = first else { fatalError() }
        } else {
            guard case .booted = first else { fatalError() }
            let file = try FileHandle(forWritingTo: meta)
            try file.seekToEnd(); try file.write(contentsOf: data); try file.close()
            try data.write(to: r.dataPath.appendingPathComponent("new"))
            try data.write(to: r.rootfsPath.appendingPathComponent("meta.db-wal"))
            for _ in 0..<3 {
                guard case .booted = await request({ fatalError("duplicate boot") }) else { fatalError("ordinary write changed mount") }
            }
            if mode == "replace" { try data.write(to: meta, options: .atomic) }
            if mode == "reset" { r.didResetWhileBooted = true }
            if mode == "arch" { try data.write(to: r.archTagPath, options: .atomic) }
        }
        for _ in 0..<3 {
            guard case .failed = await request({ fatalError("stale boot restarted") }) else { fatalError() }
            precondition(!KernelBootThread.isRunning)
        }
        print("PASS kernel reuse", mode)
    }
}
'''
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    src = root / 'Fixture.swift'
    src.write_text(fixture)
    exe = root / 'boot'
    subprocess.run(['swiftc', '-swift-version', '5', '-parse-as-library', ios / 'iSH/KernelBootThread.swift', src, '-o', exe], check=True)
    for case in ['replace', 'unverified', 'reset', 'arch']:
        subprocess.run([exe, root / case, case], check=True, timeout=10)
