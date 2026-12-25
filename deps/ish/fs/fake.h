#ifndef ISH_INTERNAL
#error "for internal use only"
#endif

#ifndef FS_FAKE_H
#define FS_FAKE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "kernel/fs.h"
#include "fs/fake-db.h"
#include "misc.h"

struct fd *fakefs_open_inode(struct mount *mount, ino_t inode);

/* Bind mount API — redirect a fakefs path to an external host directory.
 * Creates a symlink in data/ and auto-creates meta.db entries on access.
 * Can be called from Swift/ObjC after the kernel has booted.
 *
 * `read_only`: when true, the top-level mount directory's meta.db entry is
 * written with mode 0555 (dr-xr-xr-x) instead of 0755, so iSH's generic
 * N_PARENT_DIR_WRITE check rejects any create/unlink/rename/rmdir with
 * EACCES at the normal access-check layer — no special fakefs plumbing
 * required. Existing writable mounts should pass `false`. */
int fakefs_bind_mount(const char *linux_path, const char *host_path, bool read_only);
int fakefs_bind_unmount(const char *linux_path);

/* Translate a resolved host path back to a Linux path via bind mount table.
 * Returns true and writes to out_path if a match was found. */
bool fakefs_bind_mount_resolve_path(const char *resolved, char *out_path, size_t out_size);

/* Translate a Linux (guest) path to its resolved host path via bind mount
 * table. Returns true and writes to out_path on a match. Used by native
 * offload handlers that execute on the host but receive guest paths. */
bool fakefs_bind_mount_translate_path(const char *path, char *out_path, size_t out_size);

/* ===== Bind-mount file change notifications =====
 *
 * realfs write/unlink/rename/truncate hooks call fakefs_record_change()
 * with the resolved Linux path (e.g. "/var/minis/workspace/foo.txt") when
 * the path resolves under an active bind mount. Events are appended to a
 * lock-protected ring buffer; a dispatch source is signaled. The hot path
 * is non-blocking and bounded (~200ns) — buffer overflow drops the oldest
 * event.
 *
 * Consumers register via fakefs_install_change_consumer(). The handler is
 * invoked on the consumer's serial dispatch queue with a batch of events;
 * dispatch_source coalesces multiple producer signals into one wakeup.
 */

/* Op codes — keep stable, ObjC bridge mirrors these. */
#define FAKEFS_CHANGE_OP_WRITE     0
#define FAKEFS_CHANGE_OP_UNLINK    1
#define FAKEFS_CHANGE_OP_RENAME    2  /* destination of rename */
#define FAKEFS_CHANGE_OP_TRUNCATE  3

struct fakefs_change_event {
    char     linux_path[1024];
    int      op;
    int64_t  timestamp_ns; /* mach_absolute_time() raw ticks */
    uint64_t fs_context;   /* current->group->fs_context at record time; 0 if none */
};

/* Producer — called from realfs write/unlink/rename/truncate paths.
 * Cheap: lock + memcpy + dispatch_source_merge_data. Safe to call from
 * any thread. No-op if no consumer is installed. */
void fakefs_record_change(const char *linux_path, int op);

/* Consumer registration — invoked once at iSH boot from ObjC on Apple
 * builds. `handler` runs on a dedicated serial queue. `batch` and
 * `count` are stack-owned for the duration of the call; copy if you
 * need to retain. Replacing an existing consumer is allowed but not
 * expected.
 *
 * Block syntax `^` is Clang-only. On non-Apple builds (Linux/GCC) we
 * fall back to a plain function-pointer typedef so the header still
 * compiles — the matching .c stub ignores its argument either way. */
#if defined(__APPLE__)
typedef void (^fakefs_change_handler_t)(const struct fakefs_change_event *batch, int count);
#else
typedef void (*fakefs_change_handler_t)(const struct fakefs_change_event *batch, int count);
#endif
void fakefs_install_change_consumer(fakefs_change_handler_t handler);

/* Diagnostic — number of events dropped due to ring overflow since boot. */
uint64_t fakefs_change_dropped_count(void);

/* ===== Path translate hook =====
 *
 * Optional host-provided override for guest→host path translation. When set,
 * fakefs consults the hook before the global g_bind_mounts[] table for every
 * path operation (open / stat / readdir / unlink / rename / rmdir / ...).
 * The hook receives the calling thread group's opaque fs_context value, so
 * the host can route the same guest path to different host directories per
 * context. iSH itself assigns no meaning to fs_context.
 *
 * Contract:
 *   - `guest_path` has leading slash, already normalized.
 *   - `fs_context` is current->group->fs_context, opaque to iSH.
 *   - Return true and write up to `out_size-1` bytes + NUL into `out_host_path`
 *     to override translation.
 *   - Return false to fall through to the global g_bind_mounts[] table.
 *   - Must be reentrant and non-blocking (called on hot fs path).
 */
typedef bool (*fakefs_path_translate_hook_t)(
    const char *guest_path,
    uint64_t fs_context,
    char *out_host_path,
    size_t out_size);

void fakefs_set_path_translate_hook(fakefs_path_translate_hook_t hook);

/* Optional reverse counterpart to the forward path-translate hook. Called
 * from realfs_getpath() to map a host APFS path (as returned by F_GETPATH
 * on a bind-mounted fd) back to its guest path. iSH consults this hook
 * after the static g_bind_mounts[] table; return true and write the guest
 * path into `out_guest_path` to override. The hook does not receive an
 * fs_context — F_GETPATH is per-fd, and the host path itself uniquely
 * identifies which bind-mount target was resolved.
 *
 * Same hot-path contract as the forward hook: must be reentrant and non-
 * blocking.
 */
typedef bool (*fakefs_path_reverse_hook_t)(
    const char *host_path,
    char *out_guest_path,
    size_t out_size);

void fakefs_set_path_reverse_hook(fakefs_path_reverse_hook_t hook);

/* Register the absolute host path of the fakefs `data/` directory (the
 * host filesystem location backing fakefs `root_fd`). Used by
 * fakefs_bind_mount_resolve_path() to suppress "self-containing" bind
 * mounts — e.g. on a desktop OS the user can register a bind mount
 * whose host path is an ancestor of the rootfs data directory itself
 * (mounting the user's home directory, when the rootfs lives somewhere
 * underneath it). Without this guard every rootfs-internal fd would be
 * reverse-mapped to a guest path under that mount, breaking execve
 * (EACCES) and fakefs metadata lookups.
 *
 * Pass an absolute canonical path (no symlinks, no trailing slash).
 * Pass NULL or "" to clear. Stored atomically — readers see a value
 * but not necessarily the very latest write.
 */
void fakefs_set_rootfs_data_path(const char *abs_host_path);

/* ===== File deletion guard hook =====
 *
 * [FEAT-minis-fileguard] Host-provided veto for destructive path operations.
 * When installed, fakefs consults it BEFORE it removes anything for:
 *   - unlink  (op FAKEFS_GUARD_UNLINK)  — a file is about to be deleted
 *   - rmdir   (op FAKEFS_GUARD_RMDIR)   — a directory is about to be deleted
 *   - rename whose destination already exists
 *             (op FAKEFS_GUARD_REPLACE) — one file is about to be replaced by
 *                                         renaming another over it ("mv onto")
 *
 * [R19.4] In-place changes of an EXISTING regular file are guarded too:
 *   - open(2) with O_WRONLY/O_RDWR/O_TRUNC/O_APPEND on a regular file that
 *     already exists (not O_CREAT|O_EXCL, which fails EEXIST without touching
 *     it)          (op FAKEFS_GUARD_WRITE)
 *   - truncate(2) / truncate64(2) on an existing regular file
 *                                                     (op FAKEFS_GUARD_TRUNCATE)
 * Opening read-only, creating a NEW file, or a write-intent open of a
 * directory/special file never reaches the host hook.
 *
 * [R19.5/R19.6] First write / ftruncate re-check: an fd whose open was NOT
 * settled as protected (opened while its folder was unprotected, or before
 * the hook was installed) is re-checked on its first write(2) / pwrite(2) /
 * pwritev(2) / ftruncate(2) and on a writable MAP_SHARED mmap(2) (and when
 * mprotect(2) upgrades an existing shared file mapping to writable).
 *   - bind-mounted / path-translate fds: F_GETPATH + the reverse hook;
 *   - plain fakefs virtual fds (rootfs data/...): F_GETPATH gives the real
 *     host file (rootfs data/...) and generic_getpath() gives the guest path;
 *   - MAP_SHARED + PROT_WRITE on a fakefs fd is checked BEFORE the mapping is
 *     created; DENY returns EPERM with no mapping installed, ALLOW_PROTECTED
 *     (backup already taken) settles the fd. MAP_PRIVATE is not intercepted.
 *   - [R19.6] a regular fd whose fstat(2) reports st_nlink == 0 (unlinked) or
 *     whose host/guest path cannot be resolved is handled fail-closed: when
 *     the fd is still unsettled, fakefs refuses with EPERM and does NOT call
 *     the hook (Swift treats an unresolvable hostPath as "nothing to back up"
 *     and would allow it).
 *   - [R19.6] hard-link aliases: the host registers the protected host roots
 *     with fakefs_file_guard_set_protected_roots(). fakefs lazily scans them
 *     for regular files with st_nlink > 1 and builds an inode set keyed by
 *     (st_dev, st_ino). The set is rebuilt after fakefs link/unlink/rmdir/
 *     rename/bind-mount changes. At open-for-write / truncate / fd first
 *     write / mmap, a host file with st_nlink > 1 whose inode is in the set
 *     is treated as protected even when reached through an UNPROTECTED guest
 *     path: the hook is called with the representative guest path from the
 *     protected root and the real host path being written (the alias). A
 *     still-settled fd is re-checked on each write when aliases exist and its
 *     fstat reports st_nlink > 1 and the inode is in the set.
 *   - a fd received over a unix socket is re-checked on first write like any
 *     other unsettled fd.
 *   - via_hook fds (per-session workspace/offloads/... opened through the
 *     path-translate hook) now use fakefs write/pwrite/mmap wrappers too;
 *     they used to keep realfs_fdops and skip the first-write re-check.
 *   - host-side writes that never enter fakefs (Foundation/FileManager in the
 *     app) are outside this C hook; FileGuard's Swift layer guards those.
 *
 * Limits: an inode that gains a link while it is only reachable through a
 * host-side link(2) (not fakefs link/linkat) is seen after the next
 * fakefs_file_guard_invalidate_aliases() or protected-roots update; an
 * already writable shared mapping established before the hook was installed
 * is not retroactively remapped (a later mprotect upgrade is checked).
 * Paths over PATH_MAX and unreadable roots are skipped by the alias scan
 * (logged); a partially built set is retried on the next lookup.
 *
 * Contract:
 *   - `guest_path` is the absolute guest path (leading slash, normalised) the
 *     operation targets — the file/dir for UNLINK/RMDIR, the destination for
 *     REPLACE.
 *   - `host_abs` is the resolved host absolute path when the target is under a
 *     bind mount or the path-translate hook; "" when it is a plain fakefs path
 *     (then only `guest_path` is meaningful).
 *   - `fs_context` is current->group->fs_context (opaque; the host assigns
 *     meaning, e.g. which chat is asking). 0 when none.
 *   - Return a verdict: FAKEFS_GUARD_ALLOW (0) to allow a target that is not
 *     protected, FAKEFS_GUARD_ALLOW_PROTECTED (1) when the target was protected
 *     and the user allowed it (the host has saved the recovery copy), or
 *     FAKEFS_GUARD_DENY (2) to REFUSE it. A refusal makes the syscall fail with
 *     EPERM (Operation not permitted) and nothing is removed. Any other value
 *     is treated as a denial by fakefs (fail closed).
 *
 * SYNC / BLOCKING: the hook runs on the guest thread that issued the syscall,
 * before anything is deleted, and it MAY BLOCK (the host waits for the user to
 * answer a confirmation). While it blocks, the calling guest process is
 * stopped — that is the point. It must not be called from a context that
 * holds the fakefs db lock: fakefs invokes it before taking that lock and
 * before the host unlink/rename. Pass NULL to detach.
 *
 * Perf: fakefs only calls the hook for paths under "/var/minis/" (the only
 * place protected folders and external mounts live), so the common case — a
 * package install unlinking thousands of files under /usr, /tmp, /root — pays
 * a single strncmp and nothing else. */
#define FAKEFS_GUARD_UNLINK  1
#define FAKEFS_GUARD_RMDIR   2
#define FAKEFS_GUARD_REPLACE 3
/* [R19.4] In-place content changes (see above). */
#define FAKEFS_GUARD_WRITE    4
#define FAKEFS_GUARD_TRUNCATE 5

/* [R19.5] Hook verdicts. ALLOW_PROTECTED tells fakefs the opening of this
 * existing protected file was already confirmed and its recovery copy saved,
 * so the resulting writable fd does not need a first-write re-check. */
#define FAKEFS_GUARD_ALLOW            0
#define FAKEFS_GUARD_ALLOW_PROTECTED  1
#define FAKEFS_GUARD_DENY             2

typedef int (*fakefs_file_guard_hook_t)(
    const char *guest_path,
    const char *host_abs,
    int op,
    bool is_dir,
    uint64_t fs_context);

void fakefs_set_file_guard_hook(fakefs_file_guard_hook_t hook);

/* [R19.6] Register the host absolute paths of the PROTECTED folders (the host
 * side of each protected root, i.e. the real external/shared directories and
 * the per-session workspace host roots, optionally also the rootfs shadow
 * <data>/<guestPath> for plain fakefs roots). The array and its strings are
 * copied; the caller keeps ownership. count <= 0 or host_roots == NULL
 * clears the registration. fakefs derives each root's guest prefix from the
 * bind/translate reverse mapping or from the rootfs data prefix and scans
 * only regular files with st_nlink > 1. Roots whose guest prefix cannot be
 * derived are skipped. This function may be called from any thread (e.g.
 * Swift reloadConfiguration); it does not call back into the host hook.
 * Call fakefs_file_guard_invalidate_aliases() when host-side code moves or
 * links/unlinks files inside a protected root without using fakefs. */
void fakefs_file_guard_set_protected_roots(const char *const *host_roots, int count);

/* [R19.6] Drop the lazily built inode set; the next alias lookup rescans.
 * Cheap no-op when no protected roots are registered. Also called internally
 * after successful fakefs link/unlink/rmdir/rename/bind-mount changes. */
void fakefs_file_guard_invalidate_aliases(void);

/* [R19.6] Pre-mapping guard for writable shared mappings. Returns false to
 * refuse the operation with EPERM. Only acts for fds belonging to fakefs;
 * returns true for every other filesystem, for non-writable/unsettled-allow
 * cases and when no hook is installed. Callers:
 *   - kernel/mmap.c: before fd->ops->mmap for MAP_SHARED + P_WRITE, and under
 *     the mm write lock as a race re-check right before ops->mmap;
 *   - kernel/memory.c pt_set_flags(): when mprotect upgrades a P_SHARED file
 *     page to P_WRITE. May block on the hook (same contract as the other
 *     guards), so callers must not hold the fakefs db lock. */
bool fakefs_file_guard_shared_write_check(struct fd *fd);

#endif
