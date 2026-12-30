import io, sys
def rd(p):
    return io.open(p, encoding='utf-8').read()

jitC = rd('deps/ish/asbestos/guest-arm64/jit.c')
jitH = rd('deps/ish/asbestos/guest-arm64/jit.h')
kernel = rd('src/ios/iSH/ISHKernel.m')
settings = rd('src/ios/Views/Settings/ToolsSettingsView.swift')
runtime_section = rd('src/ios/Views/Settings/RuntimeJITSettingsSection.swift')
capability = rd('src/ios/Views/Settings/RuntimeJITCapability.swift')
rootfs = rd('src/ios/Views/Rootfs/RootfsManagementView.swift')
aojit = rd('src/ios/Views/Rootfs/AOJITSettingsView.swift')
jit_aot = rd('deps/ish/tools/jit_aot/gen.py')
fails = 0
def chk(lbl, v):
    global fails
    print(('PASS ' if v else 'FAIL ') + lbl)
    if not v:
        fails += 1
def between(t, a, b):
    i = t.find(a)
    if i < 0: return ''
    j = t.find(b, i + len(a))
    if j < 0: return ''
    return t[i+len(a):j]

chk("jit.c maps at region_capacity", 'map_dual(region_capacity)' in jitC and 'map_jit(region_capacity)' in jitC)
chk("setter declared both", 'void ish_jit_set_region_size(size_t bytes)' in jitC and 'void ish_jit_set_region_size(size_t bytes)' in jitH)
chk("setter band", 'bytes < (1u << 20) || bytes > REGION_SIZE' in jitC)
chk("describe real capacity", '(region_full ? region_capacity : (size_t) region_used) / 1048576.0' in jitC and '(unsigned) (region_capacity >> 20)' in jitC)
chk("kernel clamp", 'mb = ish_jit_clamp_region_mb(mb);' in kernel and 'return (mb < 16 || mb > 256) ? 192 : mb;' in kernel)
chk("kernel debugger clamp", 'if (bytes > (256u << 20)) bytes = 256u << 20;' in kernel)
chk("region ceiling", '#define REGION_SIZE (256u << 20)' in jitC
    and '_Static_assert(REGION_SIZE <= (256u << 20)' in jitC)
chk("dispatch range covers 256 MiB", 'put(e, 0xD35CFD4Au);' in jitC and 'lsr x10, x10, #28' in jitC)
chk("far stub trampoline fits code+tail in one reservation",
    'extra_words = 4 * nfar + pad_words' in jitC
    and 'off > region_capacity - code_rounded - extra_bytes' in jitC
    and '0x5800004Bu' in jitC and '0xD61F0160u' in jitC)
chk("recorded far trampolines are exported safely",
    'REL_EXIT_FAR' in jitC and 'far_exit' in jitC and 'far_stub' in jitC
    and "kind == 'far_exit'" in jit_aot and "kind == 'far_stub'" in jit_aot
    and 'adrp x11, {sp[1]}@PAGE' in jit_aot and 'i += 4' in jit_aot
    and '#define JIT_CODE_VERSION 11' in jitC)
chk("AOT direct links beyond b range are left unlinked",
    'def link_fits(site_off, dest_off)' in jit_aot
    and 'slot not in far_links' in jit_aot
    and "seg['_far_links'] = far" in jit_aot)
chk("picker exposes 16...256, default 192",
    '@AppStorage("agent.jit.regionMB") private var jitRegionMB: Int = 192' in settings
    and 'Stepper(value: $jitRegionMB, in: 16...256, step: 16)' in settings)
chk("Tools owns the single JIT toggle and live meter, RootFS keeps AOJIT only",
    settings.count('RuntimeJITRegionUsageView()') == 1
    and settings.count('RuntimeJITToggle(') == 1
    and 'RuntimeJITSettingsSection()' not in rootfs and 'RuntimeJITToggle(' not in rootfs
    and 'AOJITSettingsSection(' in rootfs
    and 'RuntimeJITSettingsSection()' not in settings
    and 'if accelMode == LinuxAcceleration.jit {' in settings
    and 'JITSetupSheet(attached: $jitDebugger)' in settings)
pending = between(jitC, 'if (!atomic_load_explicit(&jit_init_finished, memory_order_acquire)) {', 'return n < size ? n : size;')
pending_code = '\n'.join(line for line in pending.splitlines() if not line.strip().startswith('//'))
chk('pre-translation status reads only the immutable constructor registry',
    'mode: pending initialization' in pending_code and 'registered images: %u' in pending_code
    and 'aot_registered[i]->path' in pending_code and 'aot_nregistered' in pending_code
    and all(key not in pending_code for key in ('aot_images', 'aot_nimages', 'jit_abi(', 'pthread_once(', 'jit_init(')))
chk('per-image speed claims require accepted paths, not a nonempty catalog',
    'if model.didRefresh, model.runtime.isAccepted(image)' in aojit
    and 'model.runtime.registered.contains(image.recordedPath)' in aojit
    and 'guard generation == self.refreshGeneration else { return }' in aojit
    and aojit.count('AOJIT image availability could not be read.') == 1)
ao_refresh = between(aojit, 'Button { model.refreshRuntime() } label: {', '.disabled(model.refreshingRuntime')
chk('AOJIT refresh is icon-only with an accessible label and a stable progress slot',
    'LinuxRefreshGlyph(token: model.runtimeRefreshToken)' in ao_refresh
    and 'struct LinuxRefreshGlyph: View' in runtime_section
    and 'Image(systemName: "arrow.clockwise")' in runtime_section
    and '.accessibilityLabel(Text(AppLocalized("Refresh")))' in ao_refresh and '.accessibilityValue(Text(status))' in ao_refresh
    and 'Label(AppLocalized("Refresh")' not in ao_refresh)
chk('AOJIT distinguishes an incomplete report from a complete registry with a missing path',
    'if model.runtime.registeredCount == nil {' in aojit and 'badge("Waiting", color: .secondary)' in aojit
    and 'badge("Registered", color: .blue)' in aojit and 'badge("Not registered", color: .secondary)' in aojit)
chk("runtime JIT card reports real use and full fallback",
    'ISHKernel.jitRuntimeStatusReport()' in runtime_section
    and 'RegionUsage.parse(report)' in capability
    and 'value.capacityMB > 0' in capability
    and 'value.usedMB.isFinite' in capability
    and 'Exact usage is unavailable until restart.' in runtime_section
    and 'if usage.isFull {' in runtime_section
    and 'ProgressView' not in between(runtime_section, 'if usage.isFull {', '} else {')
    and 'let fraction = min(max(usage.usedMB / Double(usage.capacityMB), 0), 1)' in runtime_section
    and 'static let defaultRegionMB = 192' in capability
    and 'static let maxRegionMB = 256' in capability)
chk("S02 JIT gate is fail-closed with no probe handler or longjmp recovery",
    'static uint64_t ish_jit_probe_serviced(void) { return 0; }' in kernel
    and 'siglongjmp(' not in kernel and 'sigsetjmp(' not in kernel
    and 'ish_jit_install_guard(' not in kernel and 'ish_brk_probe(' not in kernel
    and 'g_jit_selftest_active' not in kernel and 'g_expecting_jit_trap' not in kernel
    and 'static BOOL ish_ios_self_map_selftest(void) {' in kernel)
_self_selftest = between(kernel, 'static BOOL ish_ios_self_map_selftest(void) {', '\n}\n')
chk("S02 self-map probe observes unavailable without executing generated memory",
    _self_selftest.count('return NO;') == 1 and 'mmap(' not in _self_selftest and 'mprotect(' not in _self_selftest and 'fn(' not in _self_selftest)
_jit_install = between(kernel, 'static BOOL ish_ios_install_jit_region(size_t bytes, NSString **reason) {', '\n}\n')
chk("S02 debugger route fails closed before mapping, trapping or detaching",
    'return NO;' in _jit_install and 'vm_remap(' not in _jit_install and 'ish_brk_jit_detach(' not in _jit_install and 'ish_brk_get_jit_mapping(' not in _jit_install)
_jit_memo = between(kernel, '+ (BOOL)jitSelfMapAvailable {', '\n}\n')
chk("S02 self-map capability is memoized once per process",
    'dispatch_once(&once, ^{' in _jit_memo and _jit_memo.count('ish_ios_self_map_selftest()') == 1 and 'sigaction(' not in _jit_memo)
chk("S02 existing crash recovery handler and non-iSH forwarding are preserved",
    'sa.sa_sigaction = jit_crash_handler;' in kernel
    and 'minis_crash_signal_record(sig, info, ctx, "ish-chained");' in kernel
    and 'minis_signal_finish(sig, info, ctx);' in kernel
    and 'jit_forward_non_ish_signal(sig, info, ctx);' in kernel)
b = between(kernel, 'if (!ish_os_enforces_txm() && [self jitSelfMapAvailable]) {', 'return YES;')
chk("selfmap passes size", 'ish_jit_set_region_size((size_t) mb << 20)' in b)
chk("weak import", 'ish_jit_set_region_size(size_t bytes) __attribute__((weak_import))' in kernel)
chk("footer retired literal gone", '32 MB covers most sessions' not in settings)
chk("capacity picker is a next-launch preference, not live usage",
    'AppLocalized("Next launch")' in settings and 'after restarting the app, not in the current process' in settings
    and 'jitRegionMB' not in between(runtime_section, 'struct RuntimeJITRegionUsageView:', 'struct RuntimeJITProbeSnapshot'))
chk("footer retains default and maximum region guidance",
    '192 MB default, 256 MB maximum' in settings)
chk("single mb decl", kernel.count('NSInteger mb = [[NSUserDefaults standardUserDefaults] integerForKey:@"agent.jit.regionMB"];') == 1)

def balance(s):
    i = 0; n = len(s); par = 0; brk = 0; brack = 0; state = 'code'
    while i < n:
        c = s[i]
        if state == 'code':
            if c == '"': state = 'str'
            elif c == "'": state = 'chr'
            elif c == '/' and i+1 < n and s[i+1] == '/': state = 'line'; i += 1
            elif c == '/' and i+1 < n and s[i+1] == '*': state = 'block'; i += 1
            elif c == '(': par += 1
            elif c == ')': par -= 1
            elif c == '{': brk += 1
            elif c == '}': brk -= 1
        elif state == 'str':
            if c == '\\': i += 1
            elif c == '"': state = 'code'
        elif state == 'chr':
            if c == '\\': i += 1
            elif c == "'": state = 'code'
        elif state == 'line':
            if c == '\n': state = 'code'
        elif state == 'block':
            if c == '*' and i+1 < n and s[i+1] == '/': state = 'code'; i += 1
        i += 1
    return par, brk

p, b2 = balance(jitC)
print("jit.c paren delta", p, "brace delta", b2)
chk("jit.c parentheses balanced", p == 0)
chk("jit.c braces balanced", b2 == 0)

pk, bk = balance(kernel)
print("ISHKernel.m paren delta", pk, "brace delta", bk)
chk("ISHKernel.m paren/brace balanced", pk == 0 and bk == 0)

# Exercise the production parser itself on Swift hosts. No UIKit or simulator needed.
import shutil, subprocess
swift = shutil.which('swift')
if swift:
    parser = between(capability, 'static let regionStepMB = 16', '    /// How executable memory is obtained.')
    cases = r'''
}
typealias Live = RuntimeJITCapability.LiveState
let sample = "mode: JIT\ncode region: 7.2 of 256 MB used\n"
precondition(Live.read(sample, booted: false) == .waiting)
precondition(Live.read("mode: pending initialization\n", booted: true) == .pendingInitialization)
precondition(Live.read("mode: pending initialization\n", booted: false) == .waiting)
precondition(Live.read(sample, booted: true) == .active(.init(usedMB: 7.2, capacityMB: 256, isFull: false)))
precondition(Live.read("mode: off (gadgets only)", booted: true) == .gadgets)
precondition(Live.read("mode: AOT images only (no executable memory)", booted: true) == .aotOnly)
precondition(Live.read("mode: JIT, position-independent\ncode region: 192.0 of 192 MB used (full: blocks compiled since run as gadgets)", booted: true) == .active(.init(usedMB: 192, capacityMB: 192, isFull: true)))
for invalid in ["", "mode: JIT", "mode: JIT\ncode region: 3 of 0 MB used", "mode: JIT\ncode region: nan of 32 MB used", "mode: JIT\ncode region: 33 of 32 MB used", "mode: JIT\ncode region: -1 of 32 MB used"] {
    precondition(Live.read(invalid, booted: true) == .unknown)
}
'''
    compiled = subprocess.run([swift, '-'], input='import Foundation\nstruct RuntimeJITCapability {\n' + parser + cases, text=True)
    chk("live JIT production parser samples", compiled.returncode == 0)
    # Compile the actual RootFS parser with a tiny catalog stand-in. These
    # cases deliberately keep pre-validation registration distinct from use.
    ao_parser = between(aojit, 'struct AOJITRuntimeStatus {', 'private enum AOJITPackageRepair')
    support = '''import Foundation
struct AOJITImage {
    let recordedPath: String
    func servesFamily(_ name: String) -> Bool { false }
}
struct AOJITRuntimeStatus {'''
    ao_cases = r'''
let image = AOJITImage(recordedPath: "/bin/busybox")
let prefix = "mode: pending initialization\n"
let pending = AOJITRuntimeStatus(report: prefix + "registered images: 1\n  registered /bin/busybox\n")
precondition(pending.awaitingTranslation && pending.registeredCount == 1)
precondition(pending.registered.contains(image.recordedPath) && !pending.isAccepted(image) && pending.imageCount == nil)
precondition(AOJITRuntimeStatus(report: prefix).awaitingTranslation)
let partial = AOJITRuntimeStatus(report: prefix + "registered images: 2\n  registered /bin/busybox\n")
precondition(partial.registeredCount == nil && partial.registered.isEmpty)
let empty = AOJITRuntimeStatus(report: prefix + "registered images: 0\n")
precondition(empty.awaitingTranslation && empty.registeredCount == 0 && empty.registered.isEmpty && !empty.isAccepted(image))
let other = AOJITRuntimeStatus(report: prefix + "registered images: 1\n  registered /usr/bin/node\n")
precondition(other.registeredCount == 1 && !other.registered.contains(image.recordedPath) && !other.isAccepted(image))
let live = AOJITRuntimeStatus(report: "mode: JIT\nimages: 1 in use, 1 rejected (abi abcdef01)\n  ok /bin/busybox\n  rejected /lib/libz.so\n")
precondition(!live.awaitingTranslation && live.imageCount == 1 && live.isAccepted(image))
precondition(!live.isAccepted(AOJITImage(recordedPath: "/lib/libz.so")))
precondition(!live.isAccepted(AOJITImage(recordedPath: "/usr/bin/node")))
let off = AOJITRuntimeStatus(report: "mode: off (gadgets only)\nimages: 0 in use, 0 rejected (abi abcdef01)\n")
precondition(off.hasReport && off.imageCount == 0 && !off.isAccepted(image))
let bad = AOJITRuntimeStatus(report: "")
precondition(!bad.hasReport && !bad.awaitingTranslation && bad.imageCount == nil)
'''
    compiled = subprocess.run([swift, '-'], input=support + ao_parser + ao_cases, text=True)
    chk('AOJIT pending, registered, rejected, inactive and unreadable samples', compiled.returncode == 0)
else:
    print('SKIP live JIT and AOJIT production parser samples: Swift not installed')

print("FAILS", fails)
sys.exit(1 if fails else 0)
