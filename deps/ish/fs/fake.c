#include <stdarg.h>
#include "util/verbosetrace.h"
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <limits.h>
#include <string.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <sqlite3.h>
#include <unistd.h>
#include <dirent.h>
#include <errno.h>
#include <stdatomic.h>
#if defined(__APPLE__)
#  include <os/lock.h>
#  include <dispatch/dispatch.h>
#  include <mach/mach_time.h>
#  include <Block.h>
#endif
#include "util/signpost.h"

#include "debug.h"
#include "kernel/errno.h"
#include "kernel/calls.h"
#include "kernel/fs.h"
#include "kernel/task.h"
#include "fs/fd.h"
#include "fs/dev.h"
#include "fs/inode.h"
#include "fs/real.h"
#define ISH_INTERNAL
#include "fs/fake.h"

// TODO document database

/* ===== Bind Mount Support =====
 * Allows redirecting fakefs paths to external host directories via symlinks.
 * Files under bind-mounted paths get auto-created meta.db entries on access.
 * This avoids the need to copy files into the fakefs data/ directory. */

#define FAKEFS_MAX_BIND_MOUNTS 32

/* Compute a relative symlink target from link_dir to abs_target.
 * link_dir is the absolute path of the directory containing the symlink.
 * abs_target is the absolute path the symlink should point to.
 * Result is written to out (must be PATH_MAX). Returns 0 on success. */
static int compute_relative_path(const char *link_dir, const char *abs_target,
                                  char *out, size_t out_size) {
    /* Find common prefix (up to the last shared '/') */
    size_t common = 0;
    size_t last_slash = 0;
    for (size_t i = 0; link_dir[i] && abs_target[i]; i++) {
        if (link_dir[i] != abs_target[i])
            break;
        common = i + 1;
        if (link_dir[i] == '/')
            last_slash = common;
    }
    /* If both ended at common, check for trailing slash boundary */
    if (link_dir[common] == '\0' && abs_target[common] == '/') {
        last_slash = common;
    } else if (abs_target[common] == '\0' && link_dir[common] == '/') {
        last_slash = common;
    } else {
        common = last_slash;
    }

    /* Count remaining '/' in link_dir after common prefix => number of "../" */
    int ups = 0;
    for (const char *p = link_dir + common; *p; p++) {
        if (*p == '/')
            ups++;
    }
    /* If link_dir doesn't end with '/', the last component is the dir name */
    size_t ld_len = strlen(link_dir);
    if (ld_len > 0 && link_dir[ld_len - 1] != '/')
        ups++;

    out[0] = '\0';
    for (int i = 0; i < ups; i++) {
        if (i == 0)
            strlcpy(out, "..", out_size);
        else
            strlcat(out, "/..", out_size);
    }

    /* Append the remainder of abs_target after common prefix */
    const char *suffix = abs_target + common;
    if (*suffix == '/') suffix++; /* skip leading slash */
    if (*suffix) {
        if (ups > 0) strlcat(out, "/", out_size);
        strlcat(out, suffix, out_size);
    }

    if (out[0] == '\0') {
        strlcpy(out, ".", out_size);
    }

    return 0;
}

struct fakefs_bind_mount {
    char path[PATH_MAX];      /* Linux path prefix, e.g. "/var/minis/offloads" */
    char host_path[PATH_MAX]; /* Resolved host path the symlink points to */
    int  path_len;
    int  host_path_len;
    bool active;
    bool read_only;           /* Reject write syscalls with EROFS at fakefs layer. */
};

static struct fakefs_bind_mount g_bind_mounts[FAKEFS_MAX_BIND_MOUNTS];
struct mount *g_fakefs_mount = NULL;

/* Optional host-provided override hooks for guest↔host path translation.
 * NULL unless host registers via fakefs_set_path_*_hook(). Defined here
 * (before resolve_path() / bind_mount_translate_path() so both directions
 * can consult them). */
static _Atomic(fakefs_path_translate_hook_t) g_path_translate_hook = NULL;
static _Atomic(fakefs_path_reverse_hook_t) g_path_reverse_hook = NULL;

/* [FEAT-minis-fileguard] Host-provided veto for destructive path operations.
 * NULL unless the host installs it at boot. Consulted only for paths under
 * "/var/minis/" — see fakefs_file_guard_should_block() below. */
static _Atomic(fakefs_file_guard_hook_t) g_file_guard_hook = NULL;

void fakefs_set_path_translate_hook(fakefs_path_translate_hook_t hook) {
    atomic_store_explicit(&g_path_translate_hook, hook, memory_order_release);
}

void fakefs_set_path_reverse_hook(fakefs_path_reverse_hook_t hook) {
    atomic_store_explicit(&g_path_reverse_hook, hook, memory_order_release);
}

void fakefs_set_file_guard_hook(fakefs_file_guard_hook_t hook) {
    atomic_store_explicit(&g_file_guard_hook, hook, memory_order_release);
}

/* Absolute host path of the fakefs `data/` directory, registered by the
 * host via fakefs_set_rootfs_data_path() at boot. Used to detect
 * "self-containing" bind mounts in fakefs_bind_mount_resolve_path() —
 * a mount whose host_path is an ancestor of g_rootfs_data_path would
 * cause every rootfs-internal fd to be reverse-mapped under that mount,
 * which is never what the caller wants. Empty string means "no rootfs
 * path registered" (suppression is disabled). */
static char g_rootfs_data_path[PATH_MAX] = {0};
static int g_rootfs_data_path_len = 0;

void fakefs_set_rootfs_data_path(const char *abs_host_path) {
    if (abs_host_path == NULL || abs_host_path[0] == '\0') {
        g_rootfs_data_path[0] = '\0';
        g_rootfs_data_path_len = 0;
        fprintf(stderr, "fakefs: rootfs_data_path cleared\n");
        return;
    }
    /* Strip any trailing slash so prefix arithmetic below works uniformly:
     * the ancestor check compares host_path[hlen] against '/' to enforce
     * a path-component boundary, which fails if g_rootfs_data_path itself
     * ends in '/' (it generally won't, but be defensive). */
    size_t n = strlen(abs_host_path);
    while (n > 1 && abs_host_path[n - 1] == '/') n--;
    if (n + 1 > sizeof(g_rootfs_data_path)) {
        fprintf(stderr,
                "fakefs: rootfs_data_path too long (%zu chars, max %zu) — ignored\n",
                n, sizeof(g_rootfs_data_path) - 1);
        return;
    }
    memcpy(g_rootfs_data_path, abs_host_path, n);
    g_rootfs_data_path[n] = '\0';
    g_rootfs_data_path_len = (int)n;
    fprintf(stderr, "fakefs: rootfs_data_path registered \"%s\" (len=%d)\n",
            g_rootfs_data_path, g_rootfs_data_path_len);
}

/* True if `host_path` is an ancestor of (or equal to) the registered
 * fakefs data directory. Returns false when no rootfs path is
 * registered, so the guard is a no-op until the host opts in. */
static bool fakefs_host_path_contains_rootfs(const char *host_path, int host_path_len) {
    if (g_rootfs_data_path_len == 0)
        return false;
    if (host_path_len > g_rootfs_data_path_len)
        return false;
    if (strncmp(host_path, g_rootfs_data_path, host_path_len) != 0)
        return false;
    /* Either exact match, or g_rootfs_data_path has a '/' immediately
     * after the host_path prefix (proper ancestor). Anything else is a
     * sibling-prefix false positive (e.g. /Users/x vs /Users/xyz). */
    char next = g_rootfs_data_path[host_path_len];
    return next == '/' || next == '\0';
}

/* Translate a resolved host path back to a Linux path for bind mounts.
 * e.g. "/Users/.../MinisChat/minis/<sid>/attachments/file.mp4"
 *   -> "/var/minis/attachments/file.mp4"
 * Returns true and writes to out_path if a match was found.
 *
 * Mounts whose host_path is an ancestor of the registered fakefs
 * `data/` directory are skipped — a "self-containing" mount would
 * otherwise reverse-map every rootfs-internal fd to a guest path under
 * itself, which corrupts execve / fakefs metadata lookups. The
 * suppression is no-op until fakefs_set_rootfs_data_path() is called by
 * the host. */
bool fakefs_bind_mount_resolve_path(const char *resolved, char *out_path, size_t out_size) {
    for (int i = 0; i < FAKEFS_MAX_BIND_MOUNTS; i++) {
        if (!g_bind_mounts[i].active)
            continue;
        int hlen = g_bind_mounts[i].host_path_len;
        /* Skip mounts that contain the rootfs — reverse-mapping a
         * host path inside the fakefs `data/` directory through a
         * mount whose host_path encloses it yields a bogus guest
         * path that breaks execve / metadata lookups. */
        if (fakefs_host_path_contains_rootfs(g_bind_mounts[i].host_path, hlen)) {
            /* Only log once per process per mount slot — otherwise the hot
             * path floods the log on every execve. */
            static bool warned[FAKEFS_MAX_BIND_MOUNTS] = {false};
            if (!warned[i]) {
                warned[i] = true;
                fprintf(stderr,
                        "fakefs_bind_mount_resolve_path: skipping self-containing mount slot[%d] "
                        "host=\"%s\" (ancestor of rootfs data \"%s\") — "
                        "every rootfs fd would otherwise reverse-map into this mount\n",
                        i, g_bind_mounts[i].host_path, g_rootfs_data_path);
            }
            continue;
        }
        /* Try matching as-is first */
        if (strncmp(resolved, g_bind_mounts[i].host_path, hlen) == 0 &&
            (resolved[hlen] == '/' || resolved[hlen] == '\0')) {
            snprintf(out_path, out_size, "%s%s",
                     g_bind_mounts[i].path, resolved + hlen);
            return true;
        }
        /* F_GETPATH resolves /var -> /private/var on iOS.
         * If host_path starts with /var/ but resolved starts with /private/var/,
         * try matching with the /private prefix stripped from resolved. */
        if (strncmp(g_bind_mounts[i].host_path, "/var/", 5) == 0 &&
            strncmp(resolved, "/private/var/", 13) == 0) {
            const char *resolved_no_private = resolved + 8; /* skip "/private" */
            if (strncmp(resolved_no_private, g_bind_mounts[i].host_path, hlen) == 0 &&
                (resolved_no_private[hlen] == '/' || resolved_no_private[hlen] == '\0')) {
                snprintf(out_path, out_size, "%s%s",
                         g_bind_mounts[i].path, resolved_no_private + hlen);
                return true;
            }
        }
    }
    /* Static table miss — fall through to the host-provided reverse hook
     * if one is registered. The hook knows about per-context routes that
     * are not in g_bind_mounts[]. */
    fakefs_path_reverse_hook_t reverse =
        atomic_load_explicit(&g_path_reverse_hook, memory_order_acquire);
    if (reverse != NULL && reverse(resolved, out_path, out_size))
        return true;
    return false;
}

/* Translate a Linux path to a host absolute path if under a bind mount.
 * Handles both leading-slash and no-leading-slash forms.
 * Returns true and writes to out_path if the path is under a bind mount. */
/* Public wrapper for native offload handlers. See fake.h. */
bool fakefs_bind_mount_translate_path(const char *path, char *out_path, size_t out_size);

/* Internal variant exposes whether the match came from the per-context
 * translate hook vs. the static g_bind_mounts[] table. Callers that mutate
 * meta.db need to know — hook-routed paths must NOT be stored in meta.db,
 * since the `paths` table is keyed by guest path globally, while the hook
 * can map the same guest path to different host files per fs_context. */
static bool bind_mount_translate_path_ex(const char *path, char *out_path,
                                         size_t out_size, bool *out_via_hook) {
    if (out_via_hook != NULL) *out_via_hook = false;
    /* Normalize: if path lacks leading /, prepend it for comparison.
     * Bind mount table always stores paths with leading /. */
    char normalized[MAX_PATH];
    const char *cmp_path = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        cmp_path = normalized;
    }
    /* Host-provided hook wins over the static table. The hook sees the
     * normalized (leading-slash) path and the calling task's fs_context. */
    fakefs_path_translate_hook_t hook =
        atomic_load_explicit(&g_path_translate_hook, memory_order_acquire);
    if (hook != NULL) {
        uint64_t ctx = 0;
        if (current != NULL && current->group != NULL)
            ctx = current->group->fs_context;
        if (hook(cmp_path, ctx, out_path, out_size)) {
            if (out_via_hook != NULL) *out_via_hook = true;
            return true;
        }
    }
    for (int i = 0; i < FAKEFS_MAX_BIND_MOUNTS; i++) {
        if (!g_bind_mounts[i].active)
            continue;
        int len = g_bind_mounts[i].path_len;
        if (strncmp(g_bind_mounts[i].path, cmp_path, len) == 0 &&
            (cmp_path[len] == '/' || cmp_path[len] == '\0')) {
            snprintf(out_path, out_size, "%s%s",
                     g_bind_mounts[i].host_path, cmp_path + len);
            return true;
        }
    }
    return false;
}

static bool bind_mount_translate_path(const char *path, char *out_path, size_t out_size) {
    return bind_mount_translate_path_ex(path, out_path, out_size, NULL);
}

/* Check if a path is at or under a bind mount prefix.
 * Handles both "/var/minis/..." and "var/minis/..." (without leading /). */
static bool is_under_bind_mount(const char *path) {
    char normalized[MAX_PATH];
    const char *cmp_path = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        cmp_path = normalized;
    }
    for (int i = 0; i < FAKEFS_MAX_BIND_MOUNTS; i++) {
        if (!g_bind_mounts[i].active)
            continue;
        int len = g_bind_mounts[i].path_len;
        if (strncmp(g_bind_mounts[i].path, cmp_path, len) == 0 &&
            (cmp_path[len] == '/' || cmp_path[len] == '\0'))
            return true;
    }
    return false;
}

/* Return true if `path` is at or under a bind mount that was registered
 * with read_only=true. Used by the fakefs write entry points to reject
 * modifications with EROFS. Root bypasses the DAC access_check path, so
 * relying on the meta.db 0555 mode bits alone is insufficient — we enforce
 * it here instead. */
static bool is_under_readonly_bind_mount(const char *path) {
    char normalized[MAX_PATH];
    const char *cmp_path = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        cmp_path = normalized;
    }
    for (int i = 0; i < FAKEFS_MAX_BIND_MOUNTS; i++) {
        if (!g_bind_mounts[i].active || !g_bind_mounts[i].read_only)
            continue;
        int len = g_bind_mounts[i].path_len;
        if (strncmp(g_bind_mounts[i].path, cmp_path, len) == 0 &&
            (cmp_path[len] == '/' || cmp_path[len] == '\0'))
            return true;
    }
    return false;
}

/* ===== [R19.6] Hard-link alias protection =====
 *
 * A protected file can have another name OUTSIDE every protected root: a
 * hard link created before the folder was protected, by the guest via
 * link(2)/linkat(2), or by host-side code. A path-only guard sees the alias
 * path, which matches no protected root.
 *
 * The host (Swift FileGuard) registers the host-side paths of the protected
 * roots with fakefs_file_guard_set_protected_roots(). We lazily scan them for
 * regular files with st_nlink > 1 and keep (st_dev, st_ino) -> representative
 * GUEST path. The representative path is what the hook receives as
 * `guest_path` (so FileGuard classifies/asks under the protected root); the
 * hook receives the REAL host path that is being written as `host_abs` (so
 * the recovery copy contains the bytes being overwritten).
 *
 * The guest prefix for a host root is derived without a second Swift API:
 *   - the static bind table / reverse path hook maps the host root back to
 *     its guest mount point (external folders, shared dirs, workspaces);
 *   - a rootfs shadow (<data>/<guest path>) loses the mount->root_fd host
 *     prefix (F_GETPATH) to yield the guest path directly.
 * A per-session workspace host root whose sid has no reverse mapping yet
 * falls back to the workspace guest root shape ("/var/minis/workspace").
 */
#define FAKEFS_GUARD_MAX_PROTECTED_ROOTS 512
#define FAKEFS_GUARD_MAX_SCAN_DEPTH 64

struct fakefs_guard_alias {
    dev_t dev;
    ino_t ino;
    char guest[MAX_PATH];
};

static pthread_mutex_t g_guard_alias_lock = PTHREAD_MUTEX_INITIALIZER;
/* Serializes slow rebuilds without holding g_guard_alias_lock across host
 * filesystem traversal or the reverse-path hook. */
static pthread_mutex_t g_guard_alias_rebuild_lock = PTHREAD_MUTEX_INITIALIZER;
static char (*g_guard_host_roots)[PATH_MAX] = NULL;
static int g_guard_host_root_count = 0;
static uint64_t g_guard_roots_generation = 0;
static _Thread_local bool g_guard_alias_rebuild_active = false;
static _Atomic int g_guard_roots_active = 0;
static struct fakefs_guard_alias *g_guard_aliases = NULL;
static size_t g_guard_alias_count = 0;
static size_t g_guard_alias_cap = 0;
static bool g_guard_aliases_ready = false;

static bool fakefs_file_guard_aliases_active(void) {
    return atomic_load_explicit(&g_guard_roots_active, memory_order_acquire) != 0;
}

static bool fakefs_guard_copy_abs_path(char *dst, size_t dst_size, const char *src) {
    if (src == NULL || dst_size < 2 || src[0] != '/')
        return false;
    size_t n = strlen(src);
    if (n == 0 || n >= dst_size)
        return false;
    while (n > 1 && src[n - 1] == '/')
        n--;
    memcpy(dst, src, n);
    dst[n] = '\0';
    return true;
}

static int fakefs_guard_join_path(char *out, size_t out_size, const char *base,
                                  const char *name) {
    if (strcmp(base, "/") == 0)
        return snprintf(out, out_size, "/%s", name);
    return snprintf(out, out_size, "%s/%s", base, name);
}

static bool fakefs_guard_alias_add(struct fakefs_guard_alias **aliases,
                                   size_t *alias_count, size_t *alias_cap,
                                   const struct stat *st, const char *guest_path) {
    if (st == NULL || guest_path == NULL || !S_ISREG(st->st_mode) || st->st_nlink <= 1)
        return true;
    if (guest_path[0] != '/' || strlen(guest_path) >= MAX_PATH)
        return true;
    for (size_t i = 0; i < *alias_count; i++) {
        if ((*aliases)[i].dev == st->st_dev && (*aliases)[i].ino == st->st_ino)
            return true;
    }
    if (*alias_count == *alias_cap) {
        size_t new_cap = *alias_cap == 0 ? 64 : *alias_cap * 2;
        struct fakefs_guard_alias *grown =
            realloc(*aliases, new_cap * sizeof(*grown));
        if (grown == NULL)
            return false;
        *aliases = grown;
        *alias_cap = new_cap;
    }
    struct fakefs_guard_alias *entry = &(*aliases)[(*alias_count)++];
    entry->dev = st->st_dev;
    entry->ino = st->st_ino;
    strlcpy(entry->guest, guest_path, sizeof(entry->guest));
    return true;
}

static bool fakefs_guard_scan_dir(struct fakefs_guard_alias **aliases,
                                  size_t *alias_count, size_t *alias_cap,
                                  const char *host_dir, const char *guest_dir, int depth) {
    if (depth > FAKEFS_GUARD_MAX_SCAN_DEPTH) {
        fprintf(stderr, "fakefs: file-guard alias scan: depth limit at \"%s\"\n", host_dir);
        return false;
    }
    DIR *dir = opendir(host_dir);
    if (dir == NULL) {
        fprintf(stderr, "fakefs: file-guard alias scan: cannot open host dir \"%s\"\n", host_dir);
        return false;
    }
    bool ok = true;
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0)
            continue;
        char host_child[PATH_MAX];
        int hn = fakefs_guard_join_path(host_child, sizeof(host_child), host_dir, ent->d_name);
        if (hn < 0 || (size_t)hn >= sizeof(host_child)) {
            ok = false;
            continue;
        }
        struct stat st;
        if (lstat(host_child, &st) != 0)
            continue;
        char guest_child[MAX_PATH];
        int gn = fakefs_guard_join_path(guest_child, sizeof(guest_child), guest_dir, ent->d_name);
        if (gn < 0 || (size_t)gn >= sizeof(guest_child)) {
            ok = false;
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            if (!fakefs_guard_scan_dir(aliases, alias_count, alias_cap,
                                       host_child, guest_child, depth + 1))
                ok = false;
        } else if (S_ISREG(st.st_mode) && st.st_nlink > 1) {
            if (!fakefs_guard_alias_add(aliases, alias_count, alias_cap, &st, guest_child))
                ok = false;
        }
    }
    closedir(dir);
    return ok;
}

static bool fakefs_guard_guest_root_for_host(const char *host_root,
                                             char *guest_out, size_t guest_size) {
    if (fakefs_bind_mount_resolve_path(host_root, guest_out, guest_size))
        return guest_out[0] == '/';
    if (g_fakefs_mount != NULL) {
        char data_abs[PATH_MAX];
        if (fcntl(g_fakefs_mount->root_fd, F_GETPATH, data_abs) == 0) {
            data_abs[PATH_MAX - 1] = '\0';
            size_t dlen = strlen(data_abs);
            while (dlen > 1 && data_abs[dlen - 1] == '/')
                dlen--;
            data_abs[dlen] = '\0';
            if (dlen > 1) {
                char real_root[PATH_MAX];
                const char *candidate = host_root;
                if (realpath(host_root, real_root) != NULL)
                    candidate = real_root;
                size_t rlen = strlen(candidate);
                if (rlen > dlen && strncmp(candidate, data_abs, dlen) == 0 &&
                    candidate[dlen] == '/') {
                    const char *suffix = candidate + dlen;
                    if (strlen(suffix) < guest_size) {
                        strlcpy(guest_out, suffix, guest_size);
                        return true;
                    }
                }
                if (strncmp(data_abs, "/private/var/", 13) == 0) {
                    const char *alt = data_abs + 8; /* "/var/..." */
                    size_t alen = strlen(alt);
                    if (rlen > alen && strncmp(candidate, alt, alen) == 0 &&
                        candidate[alen] == '/') {
                        const char *suffix = candidate + alen;
                        if (strlen(suffix) < guest_size) {
                            strlcpy(guest_out, suffix, guest_size);
                            return true;
                        }
                    }
                }
            }
        }
    }
    size_t hlen = strlen(host_root);
    if (hlen > 10 && strcmp(host_root + hlen - 10, "/workspace") == 0) {
        strlcpy(guest_out, "/var/minis/workspace", guest_size);
        return true;
    }
    return false;
}

static void fakefs_guard_rebuild_aliases(void) {
    char (*roots)[PATH_MAX] = NULL;
    int root_count = 0;
    uint64_t generation = 0;
    pthread_mutex_lock(&g_guard_alias_lock);
    if (g_guard_aliases_ready || g_guard_host_root_count == 0) {
        pthread_mutex_unlock(&g_guard_alias_lock);
        return;
    }
    root_count = g_guard_host_root_count;
    generation = g_guard_roots_generation;
    roots = calloc((size_t)root_count, sizeof(*roots));
    if (roots != NULL)
        memcpy(roots, g_guard_host_roots, (size_t)root_count * sizeof(*roots));
    pthread_mutex_unlock(&g_guard_alias_lock);
    if (roots == NULL) return;

    struct fakefs_guard_alias *aliases = NULL;
    size_t alias_count = 0, alias_cap = 0;
    bool complete = true;
    for (int i = 0; i < root_count; i++) {
        const char *host_root = roots[i];
        char guest_root[MAX_PATH];
        guest_root[0] = '\0';
        if (!fakefs_guard_guest_root_for_host(host_root, guest_root, sizeof(guest_root))) {
            fprintf(stderr,
                    "fakefs: file-guard alias scan: no guest mapping for protected root \"%s\"\n",
                    host_root);
            complete = false;
            continue;
        }
        struct stat st;
        if (lstat(host_root, &st) != 0) {
            complete = false;
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            if (!fakefs_guard_scan_dir(&aliases, &alias_count, &alias_cap,
                                       host_root, guest_root, 0))
                complete = false;
        } else if (S_ISREG(st.st_mode) && st.st_nlink > 1) {
            if (!fakefs_guard_alias_add(&aliases, &alias_count, &alias_cap, &st, guest_root))
                complete = false;
        }
    }
    pthread_mutex_lock(&g_guard_alias_lock);
    if (complete && generation == g_guard_roots_generation && !g_guard_aliases_ready) {
        struct fakefs_guard_alias *old_aliases = g_guard_aliases;
        g_guard_aliases = aliases;
        g_guard_alias_count = alias_count;
        g_guard_alias_cap = alias_cap;
        g_guard_aliases_ready = true;
        aliases = old_aliases;
    }
    pthread_mutex_unlock(&g_guard_alias_lock);
    free(aliases);
    free(roots);
    if (!complete)
        fprintf(stderr,
                "fakefs: file-guard alias scan incomplete; will retry\n");
}

/* Returns true when (st_dev, st_ino) is a hard-linked file inside a protected
 * root, and copies its representative guest path. Caller must NOT hold any
 * fakefs db lock: the lazy scan touches the host filesystem and, through the
 * reverse path hook, the host router. */
static bool fakefs_guard_alias_lookup(const struct stat *st,
                                      char *guest_out, size_t guest_size) {
    if (st == NULL || st->st_nlink <= 1 || guest_out == NULL || guest_size == 0)
        return false;
    if (!fakefs_file_guard_aliases_active())
        return false;
    bool found = false;
    pthread_mutex_lock(&g_guard_alias_lock);
    bool needs_rebuild = !g_guard_aliases_ready && g_guard_host_root_count > 0;
    pthread_mutex_unlock(&g_guard_alias_lock);
    if (needs_rebuild && !g_guard_alias_rebuild_active) {
        pthread_mutex_lock(&g_guard_alias_rebuild_lock);
        g_guard_alias_rebuild_active = true;
        fakefs_guard_rebuild_aliases();
        g_guard_alias_rebuild_active = false;
        pthread_mutex_unlock(&g_guard_alias_rebuild_lock);
    }
    pthread_mutex_lock(&g_guard_alias_lock);
    for (size_t i = 0; i < g_guard_alias_count; i++) {
        if (g_guard_aliases[i].dev == st->st_dev && g_guard_aliases[i].ino == st->st_ino) {
            strlcpy(guest_out, g_guard_aliases[i].guest, guest_size);
            found = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_guard_alias_lock);
    return found;
}

void fakefs_file_guard_set_protected_roots(const char *const *host_roots, int count) {
    int registered = 0;
    pthread_mutex_lock(&g_guard_alias_lock);
    free(g_guard_host_roots);
    g_guard_host_roots = NULL;
    g_guard_host_root_count = 0;
    free(g_guard_aliases);
    g_guard_aliases = NULL;
    g_guard_alias_count = 0;
    g_guard_alias_cap = 0;
    g_guard_aliases_ready = false;
    g_guard_roots_generation++;
    atomic_store_explicit(&g_guard_roots_active, 0, memory_order_release);
    if (host_roots != NULL && count > 0) {
        if (count > FAKEFS_GUARD_MAX_PROTECTED_ROOTS)
            count = FAKEFS_GUARD_MAX_PROTECTED_ROOTS;
        g_guard_host_roots = calloc((size_t)count, sizeof(*g_guard_host_roots));
        if (g_guard_host_roots != NULL) {
            for (int i = 0; i < count; i++) {
                char root[PATH_MAX];
                if (!fakefs_guard_copy_abs_path(root, sizeof(root), host_roots[i]))
                    continue;
                strlcpy(g_guard_host_roots[g_guard_host_root_count], root, PATH_MAX);
                g_guard_host_root_count++;
            }
            registered = g_guard_host_root_count;
        }
    }
    atomic_store_explicit(&g_guard_roots_active, registered > 0 ? 1 : 0,
                          memory_order_release);
    pthread_mutex_unlock(&g_guard_alias_lock);
    fprintf(stderr, "fakefs: file-guard protected host roots registered: %d\n", registered);
}

void fakefs_file_guard_invalidate_aliases(void) {
    if (!fakefs_file_guard_aliases_active())
        return;
    pthread_mutex_lock(&g_guard_alias_lock);
    /* Keep the last complete table available while rebuilding. Lookups stay
     * memory-safe under this mutex and can still protect already-known inode
     * aliases if the fresh scan is temporarily incomplete. */
    g_guard_aliases_ready = false;
    g_guard_roots_generation++;
    pthread_mutex_unlock(&g_guard_alias_lock);
}

/* [FEAT-minis-fileguard] Ask the host whether a delete/replace may proceed.
 * Called from fakefs_unlink / fakefs_rmdir / fakefs_rename(onto existing)
 * BEFORE anything is removed and OUTSIDE the fakefs db lock. The host may
 * block here while the user answers a confirmation; the guest thread that
 * issued the syscall waits with it.
 *
 * Returns true when the operation is refused (block). Only paths under
 * "/var/minis/" are ever handed to the host: protected folders and external
 * mounts live there and nowhere else, so every other namespace (/usr, /tmp,
 * /root, /etc, package installs …) skips the hook entirely with one strncmp.
 *
 * `path` is the guest path (the file/dir to remove, or the rename destination).
 * `is_dir` is only a hint for the dialog. */
static bool fakefs_file_guard_should_block(const char *path, int op, bool is_dir) {
    fakefs_file_guard_hook_t hook = atomic_load_explicit(&g_file_guard_hook, memory_order_acquire);
    if (hook == NULL || path == NULL)
        return false;
    char normalized[MAX_PATH];
    const char *guest = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        guest = normalized;
    }
    /* Only /var/minis/ (and exactly /var/minis) can hold a protected folder. */
    if (strncmp(guest, "/var/minis", 10) != 0 ||
        (guest[10] != '/' && guest[10] != '\0'))
        return false;
    /* Resolve to the host absolute path when this path is under a bind mount or
     * the path-translate hook; otherwise pass "" and let the host decide from
     * the guest path alone (host_path is NULL for plain fakefs pages). */
    char host_abs[MAX_PATH];
    host_abs[0] = '\0';
    bool via = bind_mount_translate_path_ex(guest, host_abs, sizeof(host_abs), NULL);
    if (!via)
        host_abs[0] = '\0';
    uint64_t fs_context = (current != NULL && current->group != NULL)
        ? current->group->fs_context : 0;
    /* [R19.5] 0/1 = allow, 2 = refuse. */
    return hook(guest, host_abs, op, is_dir, fs_context) == FAKEFS_GUARD_DENY;
}

/* [R19.4] In-place write / truncate guard (ops FAKEFS_GUARD_WRITE and
 * FAKEFS_GUARD_TRUNCATE). Same contract as fakefs_file_guard_should_block:
 * called on the guest thread, BEFORE the file is opened or truncated, and
 * OUTSIDE the fakefs db lock; it may block while the host asks the user.
 *
 * Only an EXISTING REGULAR FILE under "/var/minis" is ever handed to the host.
 * Read-only opens, creation of a new file, O_CREAT|O_EXCL, directories and
 * special files skip this entirely, so the common package-install / /tmp /
 * /usr paths pay a hook-null check and one flag test. */
static bool fakefs_file_guard_path_is_monitored(const char *path) {
    char normalized[MAX_PATH];
    const char *guest = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        guest = normalized;
    }
    return strncmp(guest, "/var/minis", 10) == 0 &&
           (guest[10] == '/' || guest[10] == '\0');
}

/* [R19.6] Resolve a guest path to the REAL host file (not just bind mounts):
 * bind/translate paths use the forward table; a plain fakefs virtual path is
 * <host path of mount->root_fd>/<path relative to the mount>. Returns false
 * and leaves out empty when no host path can be produced. */
static bool fakefs_file_guard_host_path(struct mount *mount, const char *guest_path,
                                        char *out, size_t out_size) {
    if (out == NULL || out_size < 2)
        return false;
    out[0] = '\0';
    if (mount == NULL || guest_path == NULL || guest_path[0] != '/')
        return false;
    char translated[PATH_MAX];
    if (bind_mount_translate_path_ex(guest_path, translated, sizeof(translated), NULL) &&
        translated[0] == '/') {
        strlcpy(out, translated, out_size);
        return true;
    }
    char root_abs[PATH_MAX];
    if (fcntl(mount->root_fd, F_GETPATH, root_abs) != 0)
        return false;
    root_abs[PATH_MAX - 1] = '\0';
    const char *rel = fix_path(guest_path);
    if (rel == NULL)
        return false;
    while (*rel == '/')
        rel++;
    int n = snprintf(out, out_size, "%s/%s", root_abs, rel);
    return n > 0 && (size_t)n < out_size;
}

/* [R19.5/R19.6] Ask the hook for a verdict (0 allow, 1 allow-protected, 2
 * deny) with an explicit guest path and the REAL host path being changed.
 * Returns 0 when there is no hook; an unexpected verdict is a denial. */
static int fakefs_file_guard_call_hook_ex(const char *guest_path, const char *host_abs,
                                          int op, bool is_dir) {
    fakefs_file_guard_hook_t hook = atomic_load_explicit(&g_file_guard_hook, memory_order_acquire);
    if (hook == NULL || guest_path == NULL)
        return FAKEFS_GUARD_ALLOW;
    uint64_t fs_context = (current != NULL && current->group != NULL)
        ? current->group->fs_context : 0;
    int verdict = hook(guest_path, host_abs != NULL ? host_abs : "", op, is_dir, fs_context);
    if (verdict == FAKEFS_GUARD_ALLOW || verdict == FAKEFS_GUARD_ALLOW_PROTECTED)
        return verdict;
    return FAKEFS_GUARD_DENY;
}

/* [R19.6] Same for a /var/minis guest path: passes the real host file path
 * for plain fakefs virtual files too, so the Swift side can stash the bytes
 * (it falls back to allowing when host_abs is empty). */
static int fakefs_file_guard_call_hook(const char *path, int op) {
    fakefs_file_guard_hook_t hook = atomic_load_explicit(&g_file_guard_hook, memory_order_acquire);
    if (hook == NULL || path == NULL)
        return FAKEFS_GUARD_ALLOW;
    if (!fakefs_file_guard_path_is_monitored(path))
        return FAKEFS_GUARD_ALLOW;
    char normalized[MAX_PATH];
    const char *guest = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        guest = normalized;
    }
    char host_abs[PATH_MAX];
    host_abs[0] = '\0';
    if (!fakefs_file_guard_host_path(g_fakefs_mount, guest, host_abs, sizeof(host_abs)))
        host_abs[0] = '\0';
    return fakefs_file_guard_call_hook_ex(guest, host_abs, op, false);
}

/* open(2): the file already exists (stat succeeded) and the open may change
 * its contents (O_WRONLY / O_RDWR / O_TRUNC / O_APPEND). `translated` is true
 * when host_abs is a valid host absolute path (bind mount / path-translate
 * hook); otherwise the existence probe goes through the fakefs root fd.
 *
 * Returns the hook verdict (FAKEFS_GUARD_DENY blocks the open). *out_checked
 * tells fakefs_open whether the resulting fd is already SETTLED for the
 * first-write recheck [R19.5]:
 *   - read-only / non-write-intent opens: yes (they cannot write);
 *   - paths outside /var/minis: yes (never protected);
 *   - brand-new files, O_CREAT|O_EXCL, or non-regular targets: yes (nothing
 *     pre-existing whose content could change);
 *   - an existing regular file ALLOWED as protected: yes (user allowed and
 *     the recovery copy was saved by the host);
 *   - an existing regular file allowed as NOT protected (folder switch off):
 *     NO — the folder may become protected while this fd is open, so the
 *     first write/ftruncate re-checks the path through the hook;
 *   - no hook installed yet: NO (the first write re-checks once installed);
 *   - [R19.6] a hard-link alias of a protected inode reached through any
 *     guest path: the hook is asked about the representative protected guest
 *     path with host_abs = the real host file being opened. */
static int fakefs_file_guard_open_check(struct mount *mount, const char *path,
                                        int flags, bool translated,
                                        const char *host_abs, bool *out_checked) {
    *out_checked = false;
    if (path == NULL)
        return FAKEFS_GUARD_ALLOW;
    bool writable = (flags & (O_WRONLY_ | O_RDWR_)) != 0;
    bool write_intent = (flags & (O_WRONLY_ | O_RDWR_ | O_TRUNC_ | O_APPEND_)) != 0;
    if (!write_intent) {
        *out_checked = true;
        return FAKEFS_GUARD_ALLOW;
    }
    /* O_CREAT|O_EXCL either fails EEXIST on an existing name (nothing is
     * touched) or creates a brand-new file. */
    if ((flags & O_CREAT_) && (flags & O_EXCL_)) {
        *out_checked = true;
        return FAKEFS_GUARD_ALLOW;
    }
    bool monitored = fakefs_file_guard_path_is_monitored(path);
    fakefs_file_guard_hook_t hook = atomic_load_explicit(&g_file_guard_hook, memory_order_acquire);
    if (!monitored && hook == NULL) {
        *out_checked = true;
        return FAKEFS_GUARD_ALLOW;
    }
    if (!monitored && !fakefs_file_guard_aliases_active()) {
        *out_checked = true;
        return FAKEFS_GUARD_ALLOW;
    }
    struct stat guard_st;
    bool exists = false;
    if (translated) {
        if (host_abs != NULL && host_abs[0] != '\0' && stat(host_abs, &guard_st) == 0)
            exists = true;
    } else {
        if (fstatat(mount->root_fd, fix_path(path), &guard_st, 0) == 0)
            exists = true;
    }
    if (!exists || !S_ISREG(guard_st.st_mode)) {
        /* New file creation, or a non-regular target (pipe/device/dir). */
        *out_checked = true;
        return FAKEFS_GUARD_ALLOW;
    }
    char normalized[MAX_PATH];
    const char *guest = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        guest = normalized;
    }
    char alias_guest[MAX_PATH];
    alias_guest[0] = '\0';
    bool promoted = false;
    if (guard_st.st_nlink > 1 && fakefs_file_guard_aliases_active() &&
        fakefs_guard_alias_lookup(&guard_st, alias_guest, sizeof(alias_guest)))
        promoted = true;
    if (!monitored && !promoted) {
        *out_checked = true;
        return FAKEFS_GUARD_ALLOW;
    }
    if (hook == NULL)
        return FAKEFS_GUARD_ALLOW;      /* re-check at first write */
    char actual_host[PATH_MAX];
    actual_host[0] = '\0';
    if (translated) {
        if (host_abs != NULL && host_abs[0] != '\0')
            strlcpy(actual_host, host_abs, sizeof(actual_host));
    } else if (!fakefs_file_guard_host_path(mount, guest, actual_host, sizeof(actual_host))) {
        actual_host[0] = '\0';
    }
    /* The alias promotion path always has a real host file; a plain monitored
     * path without a resolved host path keeps the old empty-host behaviour and
     * Swift decides from guest_path alone. */
    int verdict = fakefs_file_guard_call_hook_ex(promoted ? alias_guest : guest,
                                                 actual_host, FAKEFS_GUARD_WRITE, false);
    if (verdict == FAKEFS_GUARD_DENY)
        return verdict;
    if (!writable || verdict == FAKEFS_GUARD_ALLOW_PROTECTED)
        *out_checked = true;
    return verdict;
}

/* truncate(2)/truncate64(2) -> fakefs_setattr(attr_size). [R19.6] Hard-link
 * aliases of protected inodes are promoted here too: any guest path whose
 * real host file has st_nlink > 1 may hit the protected inode set. */
static int fakefs_file_guard_truncate_verdict(struct mount *mount, const char *path) {
    if (path == NULL)
        return FAKEFS_GUARD_ALLOW;
    fakefs_file_guard_hook_t hook = atomic_load_explicit(&g_file_guard_hook, memory_order_acquire);
    if (hook == NULL)
        return FAKEFS_GUARD_ALLOW;
    bool monitored = fakefs_file_guard_path_is_monitored(path);
    if (!monitored && !fakefs_file_guard_aliases_active())
        return FAKEFS_GUARD_ALLOW;
    char guard_host[PATH_MAX];
    guard_host[0] = '\0';
    struct stat guard_st;
    bool translated = bind_mount_translate_path_ex(path, guard_host, sizeof(guard_host), NULL);
    if (translated) {
        if (stat(guard_host, &guard_st) != 0)
            return FAKEFS_GUARD_ALLOW;
    } else {
        if (fstatat(mount->root_fd, fix_path(path), &guard_st, 0) != 0)
            return FAKEFS_GUARD_ALLOW;
    }
    if (!S_ISREG(guard_st.st_mode))
        return FAKEFS_GUARD_ALLOW;
    char normalized[MAX_PATH];
    const char *guest = path;
    if (path[0] != '/') {
        snprintf(normalized, sizeof(normalized), "/%s", path);
        guest = normalized;
    }
    char alias_guest[MAX_PATH];
    alias_guest[0] = '\0';
    bool promoted = false;
    if (guard_st.st_nlink > 1 && fakefs_file_guard_aliases_active() &&
        fakefs_guard_alias_lookup(&guard_st, alias_guest, sizeof(alias_guest)))
        promoted = true;
    if (!monitored && !promoted)
        return FAKEFS_GUARD_ALLOW;
    if (!translated) {
        char computed_host[PATH_MAX];
        if (fakefs_file_guard_host_path(mount, guest, computed_host, sizeof(computed_host)))
            strlcpy(guard_host, computed_host, sizeof(guard_host));
        else
            guard_host[0] = '\0';
    }
    return fakefs_file_guard_call_hook_ex(promoted ? alias_guest : guest, guard_host,
                                          FAKEFS_GUARD_TRUNCATE, false);
}

/* [R19.5/R19.6] First write / ftruncate / mmap on a descriptor that was NOT
 * settled at open, or on a settled descriptor whose inode is now a hard-link
 * alias of a protected file. The host fd is resolved back to a guest path and
 * handed to the same hook. Once allowed (or once nothing can be protected
 * through it) the fd is marked settled; when the hook is not installed yet it
 * stays unsettled so the first write after installation re-checks. */
#define FAKEFS_GUARD_FD_NO_HOOK    (-2)

/* True only when a SETTLED fd must be re-checked because fstat(2) says its
 * inode has a hard link inside a protected root (e.g. the file was linked
 * into a protected folder, or a protected folder was enabled, after open).
 * An unlinked fd (st_nlink == 0) is NOT a reason to re-check a settled fd:
 * it was already allowed/backed up at open or on its first write. */
static bool fakefs_file_guard_fd_alias_risk(struct fd *fd) {
    if (fd == NULL || fd->real_fd < 0 || !fakefs_file_guard_aliases_active())
        return false;
    struct stat st;
    if (fstat(fd->real_fd, &st) != 0)
        return false;
    if (st.st_nlink <= 1)
        return false;
    char alias_guest[MAX_PATH];
    return fakefs_guard_alias_lookup(&st, alias_guest, sizeof(alias_guest));
}

static int fakefs_file_guard_fd_check(struct fd *fd, int op) {
    if (fd == NULL || fd->real_fd < 0)
        return FAKEFS_GUARD_ALLOW_PROTECTED;    /* no host file behind it */
    fakefs_file_guard_hook_t hook = atomic_load_explicit(&g_file_guard_hook, memory_order_acquire);
    if (hook == NULL)
        return FAKEFS_GUARD_FD_NO_HOOK;
    int host_flags = fcntl(fd->real_fd, F_GETFL, 0);
    if (host_flags >= 0 && (host_flags & O_ACCMODE) == O_RDONLY)
        return FAKEFS_GUARD_ALLOW_PROTECTED;    /* cannot write through it */
    struct stat fst;
    if (fstat(fd->real_fd, &fst) != 0)
        return FAKEFS_GUARD_DENY;               /* cannot inspect: fail closed */
    if (fst.st_nlink == 0)
        return FAKEFS_GUARD_DENY;               /* unlinked inode: no host backup */
    char host_path[PATH_MAX];
    host_path[0] = '\0';
    bool got_host = (fcntl(fd->real_fd, F_GETPATH, host_path) == 0 && host_path[0] != '\0');
    if (got_host)
        host_path[PATH_MAX - 1] = '\0';
    char guest[MAX_PATH];
    guest[0] = '\0';
    bool got_guest = false;
    if (got_host && fakefs_bind_mount_resolve_path(host_path, guest, sizeof(guest))) {
        got_guest = (guest[0] == '/');
    }
    if (!got_guest) {
        guest[0] = '\0';
        /* [R19.6] Plain fakefs virtual files: generic_getpath() maps the real
         * host fd (data/...) back to the guest path through the mount table
         * (realfs_getpath + mount->point). "/" is the "outside source"
         * fallback of realfs_getpath and is never trusted as a guest path. */
        if (generic_getpath(fd, guest) == 0 && guest[0] == '/' &&
            strcmp(guest, "/") != 0)
            got_guest = true;
        else
            guest[0] = '\0';
    }
    char alias_guest[MAX_PATH];
    alias_guest[0] = '\0';
    bool promoted = false;
    if (fst.st_nlink > 1 && fakefs_file_guard_aliases_active() &&
        fakefs_guard_alias_lookup(&fst, alias_guest, sizeof(alias_guest)))
        promoted = true;
    if (!got_host || (!got_guest && !promoted)) {
        /* An unlinked/renamed-away or otherwise unresolvable fd: the Swift
         * side treats a non-lstat-able hostPath as "nothing to save" and
         * allows, so never hand it an uncertain path. Fail closed. */
        return FAKEFS_GUARD_DENY;
    }
    if (!promoted && !fakefs_file_guard_path_is_monitored(guest))
        return FAKEFS_GUARD_ALLOW_PROTECTED;    /* ordinary path: settle */
    return fakefs_file_guard_call_hook_ex(promoted ? alias_guest : guest,
                                          host_path, op, false);
}

/* Shared by the write/pwrite/ftruncate/mmap wrappers. */
static bool fakefs_file_guard_before_write(struct fd *fd) {
    bool checked = atomic_load_explicit(&fd->file_guard_checked, memory_order_acquire);
    if (checked && !fakefs_file_guard_fd_alias_risk(fd))
        return true;
    int verdict = fakefs_file_guard_fd_check(fd, FAKEFS_GUARD_WRITE);
    if (verdict == FAKEFS_GUARD_DENY)
        return false;
    if (!checked && verdict != FAKEFS_GUARD_FD_NO_HOOK)
        atomic_store_explicit(&fd->file_guard_checked, true, memory_order_release);
    return true;
}

/* [R19.6] ftruncate(2) shares the same rules as write: an unsettled fd is
 * checked once (TRUNCATE op) and settled; a settled fd is re-checked only
 * when its inode is a protected hard-link alias. A read-only fd is left to
 * the filesystem to refuse. */
static bool fakefs_file_guard_before_ftruncate(struct fd *fd) {
    bool checked = atomic_load_explicit(&fd->file_guard_checked, memory_order_acquire);
    if (!checked) {
        int host_flags = fcntl(fd->real_fd, F_GETFL, 0);
        if (host_flags >= 0 && (host_flags & O_ACCMODE) == O_RDONLY)
            return true;
        int verdict = fakefs_file_guard_fd_check(fd, FAKEFS_GUARD_TRUNCATE);
        if (verdict == FAKEFS_GUARD_DENY)
            return false;
        if (verdict != FAKEFS_GUARD_FD_NO_HOOK)
            atomic_store_explicit(&fd->file_guard_checked, true, memory_order_release);
        return true;
    }
    if (!fakefs_file_guard_fd_alias_risk(fd))
        return true;
    return fakefs_file_guard_fd_check(fd, FAKEFS_GUARD_TRUNCATE) != FAKEFS_GUARD_DENY;
}

/* fakefs_fdops.write / .pwrite [R19.5]. The realfs implementations are one
 * write(2)/pwrite(2) on fd->real_fd and are declared in fs/real.h. */
static ssize_t fakefs_write(struct fd *fd, const void *buf, size_t bufsize) {
    if (!fakefs_file_guard_before_write(fd))
        return _EPERM;
    return realfs_write(fd, buf, bufsize);
}

static ssize_t fakefs_pwrite(struct fd *fd, const void *buf, size_t bufsize, off_t off) {
    if (!fakefs_file_guard_before_write(fd))
        return _EPERM;
    return realfs_pwrite(fd, buf, bufsize, off);
}

/* [R19.6] Writable shared mappings write memory directly after mmap returns,
 * so a later write(2) check would never see the change. Check BEFORE the
 * mapping is established: DENY -> EPERM and nothing is mapped; allow (or an
 * already protected+backed-up fd) -> proceed and settle. MAP_PRIVATE copies
 * on write and never changes the file, so it is not intercepted here. */
static int fakefs_mmap(struct fd *fd, struct mem *mem, page_t start, pages_t pages,
                       off_t offset, int prot, int flags) {
    if ((flags & MMAP_SHARED) && (prot & P_WRITE) &&
        !fakefs_file_guard_before_write(fd))
        return _EPERM;
    return realfs_mmap(fd, mem, start, pages, offset, prot, flags);
}

/* Called from kernel/mmap.c outside the mm lock (pre-check, may prompt) and
 * from kernel/memory.c pt_set_flags() when mprotect upgrades an existing
 * P_SHARED file page to P_WRITE. Only fakefs fds are ours. */
bool fakefs_file_guard_shared_write_check(struct fd *fd) {
    if (fd == NULL || fd->mount == NULL || fd->mount->fs != &fakefs)
        return true;
    if (fd->real_fd < 0)
        return true;    /* no host regular file behind it */
    return fakefs_file_guard_before_write(fd);
}

/* Auto-create a meta.db entry for a path under a bind mount.
 * Probes the host filesystem to determine if it's a file or directory. */
static inode_t bind_mount_ensure_inode(struct fakefs_db *fs, struct mount *mount,
                                       const char *path) {
    db_begin_read(fs);
    inode_t ino = path_get_inode(fs, path);
    db_commit(fs);
    if (ino != 0)
        return ino;

    /* Check if it exists on host — use direct path for bind mounts */
    struct stat host_stat;
    char host_abs[PATH_MAX];
    if (bind_mount_translate_path(path, host_abs, sizeof(host_abs))) {
        if (stat(host_abs, &host_stat) < 0)
            return 0;
    } else if (fstatat(mount->root_fd, fix_path(path), &host_stat, AT_SYMLINK_NOFOLLOW) < 0) {
        if (fstatat(mount->root_fd, fix_path(path), &host_stat, 0) < 0)
            return 0;
    }

    uint32_t mode;
    if (S_ISDIR(host_stat.st_mode))
        mode = S_IFDIR | 0755;
    else if (S_ISLNK(host_stat.st_mode))
        mode = S_IFLNK | 0777;
    else
        mode = S_IFREG | 0644;

    struct ish_stat ishstat = {.mode = mode, .uid = 0, .gid = 0, .rdev = 0};
    db_begin_write(fs);
    ino = path_create(fs, path, &ishstat);
    db_commit(fs);
    return ino;
}

// this exists only to override readdir to fix the returned inode numbers
static struct fd_ops fakefs_fdops;
/* [R19.6] fds opened through the path-translate hook keep realfs_fdops'
 * readdir/read semantics but get fakefs' write/pwrite/mmap wrappers so the
 * first-write/ftruncate/mmap guard covers per-session workspace and offloads
 * too. (They used to return early with realfs_fdops, skipping the re-check.) */
static struct fd_ops fakefs_hook_fdops;

static struct fd *fakefs_open(struct mount *mount, const char *path, int flags, int mode) {
    struct fakefs_db *fs = &mount->fakefs;

    /* Reject any write-intent open under a read-only bind mount.
     * iSH processes run as root and bypass the meta.db mode DAC check,
     * so the 0555 bits on the mount dir don't actually block anything. */
    if ((flags & (O_WRONLY_ | O_RDWR_ | O_CREAT_ | O_TRUNC_ | O_APPEND_)) &&
        is_under_readonly_bind_mount(path)) {
        return ERR_PTR(_EROFS);
    }

    /* For bind-mounted paths, open directly via host absolute path
     * instead of relying on symlink traversal (which iOS sandbox may block). */
    char host_abs[PATH_MAX];
    struct fd *fd;
    bool via_hook = false;
    bool via_bind = bind_mount_translate_path_ex(path, host_abs, sizeof(host_abs), &via_hook);
    /* [R19.4/R19.5] In-place write guard: a write-intent open of an existing
     * regular file asks the host BEFORE anything is opened or truncated. Runs
     * outside the fakefs db lock. A refusal returns EPERM and the file is
     * untouched. `guard_checked` marks the fd as settled for the first-write
     * recheck (see fakefs_file_guard_open_check). */
    bool guard_checked = false;
    if (fakefs_file_guard_open_check(mount, path, flags, via_bind, host_abs, &guard_checked)
            == FAKEFS_GUARD_DENY)
        return ERR_PTR(_EPERM);
    if (via_bind) {
        int real_flags = 0;
        if (flags & O_RDONLY_) real_flags |= O_RDONLY;
        if (flags & O_WRONLY_) real_flags |= O_WRONLY;
        if (flags & O_RDWR_) real_flags |= O_RDWR;
        if (flags & O_CREAT_) real_flags |= O_CREAT;
        if (flags & O_EXCL_) real_flags |= O_EXCL;
        if (flags & O_TRUNC_) real_flags |= O_TRUNC;
        if (flags & O_APPEND_) real_flags |= O_APPEND;
        if (flags & O_NONBLOCK_) real_flags |= O_NONBLOCK;
        if (flags & O_NOFOLLOW_) real_flags |= O_NOFOLLOW;
        int fd_no = open(host_abs, real_flags, 0666);
        if (fd_no < 0) {
            return ERR_PTR(errno_map());
        }
        /* Bind-mount fast path opens the host file directly, bypassing
         * realfs_open. Emit the change event here so consumers (e.g. the
         * iCloud SessionFile sync tracker) see writes/creates/truncates
         * landing in bind-mounted dirs. We pass the *guest* path so the
         * Swift consumer can resolve the bind mount → session mapping
         * without needing to know about host APFS layout. */
        if (flags & (O_CREAT_ | O_TRUNC_ | O_WRONLY_ | O_RDWR_ | O_APPEND_)) {
            fakefs_record_change(path, FAKEFS_CHANGE_OP_WRITE);
        }
        fd = fd_create(&realfs_fdops);
        fd->real_fd = fd_no;
        fd->dir = NULL;
    } else {
        fd = realfs.open(mount, path, flags, 0666);
        if (IS_ERR(fd))
            return fd;
    }
    /* Hook-routed paths intentionally bypass meta.db: the `paths` table is
     * keyed globally by guest path, but the hook can map the same guest
     * path to different host files per fs_context. Storing them would
     * collide across contexts (one row, N host files). For these paths we
     * synthesize the fake inode from the host inode so operations within a
     * single fd still behave consistently. */
    if (via_hook) {
        struct stat host_stat;
        if (fstat(fd->real_fd, &host_stat) == 0)
            fd->fake_inode = (ino_t)host_stat.st_ino;
        else
            fd->fake_inode = 1;  /* non-zero so the ENOENT branch below is skipped */
        fd->ops = &fakefs_hook_fdops;
        fd->fake_via_hook = true;
        if (guard_checked)
            atomic_store_explicit(&fd->file_guard_checked, true, memory_order_relaxed);
        return fd;
    }
    // [T-ish-open-read-txn] A deferred (read) transaction does not take the
    // WAL writer lock, so plain opens stop serializing against every other
    // meta.db write.
    // [T-ish-exec-fewer-meta-txns] Two things happen in that one transaction:
    //  - O_CREAT opens look the path up here too. Shell redirections
    //    (`>/dev/null`, `>>log`) overwhelmingly hit existing files, and
    //    BEGIN IMMEDIATE for them took the writer lock for nothing (14% of
    //    fs->lock waiters in the 40-way storm). Only an actual create
    //    upgrades to a write transaction below, re-checking under it.
    //  - the stat row is read while the lock is held anyway, so the fstat
    //    generic_openat issues next does not need a transaction of its own.
    db_begin_read(fs);
    fd->fake_inode = path_get_inode(fs, path);
    if (fd->fake_inode != 0) {
        struct ish_stat ishstat;
        if (inode_read_stat_if_exist(fs, fd->fake_inode, &ishstat)) {
            fd->fake_open_stat.mode = ishstat.mode;
            fd->fake_open_stat.uid = ishstat.uid;
            fd->fake_open_stat.gid = ishstat.gid;
            fd->fake_open_stat.rdev = ishstat.rdev;
            fd->fake_open_stat.valid = true;
        }
    }
    db_commit(fs);
    if (fd->fake_inode == 0 && (flags & O_CREAT_)) {
        struct ish_stat ishstat;
        ishstat.mode = mode | S_IFREG;
        ishstat.uid = current->euid;
        ishstat.gid = current->egid;
        ishstat.rdev = 0;
        db_begin_write(fs);
        // Another task may have created the row between the two transactions.
        fd->fake_inode = path_get_inode(fs, path);
        if (fd->fake_inode == 0) {
            path_create(fs, path, &ishstat);
            fd->fake_inode = path_get_inode(fs, path);
        }
        db_commit(fs);
    }
    if (fd->fake_inode == 0) {
        /* Auto-create for bind-mounted paths */
        if (is_under_bind_mount(path)) {
            fd->fake_inode = bind_mount_ensure_inode(fs, mount, path);
        }
        if (fd->fake_inode == 0) {
            fd_close(fd);
            return ERR_PTR(_ENOENT);
        }
    }
    fd->ops = &fakefs_fdops;
    if (guard_checked)
        atomic_store_explicit(&fd->file_guard_checked, true, memory_order_relaxed);
    // [T-ish-openat-inode-early-ref] Take the inode reference NOW, before
    // generic_openat's fstat. With it held, an unlink racing this open finds
    // the inode live in inode_check_orphaned and defers the metadata
    // cleanup to our last close instead of deleting the row from under us —
    // the invariant that inodes_lock-around-fstat in generic_openat
    // (d57b6d26) exists for, established without holding that lock across
    // a SQLite read. generic_openat sees fd->inode set and runs fstat
    // unlocked. inode_get takes its own mount reference; fd->mount is set
    // by the caller afterwards, as before.
    fd->inode = inode_get(mount, fd->fake_inode);
    if (fd->inode == NULL) {
        fd_close(fd);
        return ERR_PTR(_ENOMEM);
    }
    return fd;
}

// WARNING: giant hack, just for file providerws
struct fd *fakefs_open_inode(struct mount *mount, ino_t inode) {
    struct fakefs_db *fs = &mount->fakefs;
    db_begin_read(fs);
    sqlite3_stmt *stmt = fs->stmt.path_from_inode;
    sqlite3_bind_int64(stmt, 1, inode);
step:
    if (!db_exec(fs, stmt)) {
        db_reset(fs, stmt);
        db_rollback(fs);
        return ERR_PTR(_ENOENT);
    }
    const char *path = (const char *) sqlite3_column_text(stmt, 0);
    struct fd *fd = realfs.open(mount, path, O_RDWR_, 0);
    if (PTR_ERR(fd) == _EISDIR)
        fd = realfs.open(mount, path, O_RDONLY_, 0);
    if (PTR_ERR(fd) == _ENOENT)
        goto step;
    db_reset(fs, stmt);
    db_commit(fs);
    fd->fake_inode = inode;
    fd->ops = &fakefs_fdops;
    return fd;
}

static int fakefs_link(struct mount *mount, const char *src, const char *dst) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(dst))
        return _EROFS;
    /* Hook-routed paths can't share meta.db rows, so hard-linking them is
     * not supported. Perform a host link() directly between translated host
     * paths when both endpoints are hook-routed. Mixing hook + non-hook
     * sides returns EXDEV, matching cross-fs link semantics. */
    char host_src[PATH_MAX], host_dst[PATH_MAX];
    bool src_hook = false, dst_hook = false;
    bool src_bind = bind_mount_translate_path_ex(src, host_src, sizeof(host_src), &src_hook);
    bool dst_bind = bind_mount_translate_path_ex(dst, host_dst, sizeof(host_dst), &dst_hook);
    if (src_hook != dst_hook)
        return _EXDEV;
    if (src_hook) {
        if (link(host_src, host_dst) < 0)
            return errno_map();
        fakefs_record_change(dst, FAKEFS_CHANGE_OP_WRITE);
        fakefs_file_guard_invalidate_aliases();
        return 0;
    }
    (void)src_bind; (void)dst_bind;
    db_begin_write(fs);
    int err = realfs.link(mount, src, dst);
    if (err < 0) {
        db_rollback(fs);
        return err;
    }
    path_link(fs, src, dst);
    db_commit(fs);
    fakefs_file_guard_invalidate_aliases();
    return 0;
}

static int fakefs_unlink(struct mount *mount, const char *path) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(path))
        return _EROFS;
    /* [FEAT-minis-fileguard] A delete in a protected folder / protected
     * external mount asks the user first. Runs before anything is removed and
     * outside the db lock (the host may block while the dialog is up). */
    if (fakefs_file_guard_should_block(path, FAKEFS_GUARD_UNLINK, false))
        return _EPERM;
    char host_abs[PATH_MAX];
    bool via_hook = false;
    bool via_bind = bind_mount_translate_path_ex(path, host_abs, sizeof(host_abs), &via_hook);
    /* Hook-routed paths bypass meta.db entirely (see fakefs_open). */
    if (via_hook) {
        if (unlink(host_abs) < 0)
            return errno_map();
        fakefs_record_change(path, FAKEFS_CHANGE_OP_UNLINK);
        fakefs_file_guard_invalidate_aliases();
        return 0;
    }
    /* Auto-create entry if under bind mount so path_unlink won't die */
    if (is_under_bind_mount(path))
        bind_mount_ensure_inode(fs, mount, path);
    /* [T-ish-bind-host-op-unlocked] On a bind mount the host call goes first,
     * OUTSIDE fs->lock. A bind mount can be an iCloud / File Provider folder,
     * where unlink / rename / mkdir can block for minutes (the provider waits
     * on a sync). Holding the global meta.db lock across that froze every
     * other guest file operation, so nothing could even exec `ps`, and the
     * blocked task could not be killed. The metadata update follows in its
     * own short transaction; bind-mount rows are re-created on demand
     * (bind_mount_ensure_inode), so the brief gap between the two is benign. */
    if (via_bind && unlink(host_abs) < 0)
        return errno_map();
    db_begin_write(fs);
    if (!via_bind) {
        int err = realfs.unlink(mount, path);
        if (err < 0) {
            db_rollback(fs);
            return err;
        }
    }
    ino_t ino = path_unlink(fs, path);
    db_commit(fs);
    if (via_bind)
        fakefs_record_change(path, FAKEFS_CHANGE_OP_UNLINK);
    inode_check_orphaned(mount, ino);
    fakefs_file_guard_invalidate_aliases();
    return 0;
}

static int fakefs_rmdir(struct mount *mount, const char *path) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(path))
        return _EROFS;
    /* [FEAT-minis-fileguard] Directory delete in a protected folder. */
    if (fakefs_file_guard_should_block(path, FAKEFS_GUARD_RMDIR, true))
        return _EPERM;
    char host_abs[PATH_MAX];
    bool via_hook = false;
    bool via_bind = bind_mount_translate_path_ex(path, host_abs, sizeof(host_abs), &via_hook);
    if (via_hook) {
        if (rmdir(host_abs) < 0)
            return errno_map();
        fakefs_record_change(path, FAKEFS_CHANGE_OP_UNLINK);
        fakefs_file_guard_invalidate_aliases();
        return 0;
    }
    if (is_under_bind_mount(path))
        bind_mount_ensure_inode(fs, mount, path);
    /* [T-ish-bind-host-op-unlocked] Host call first, outside fs->lock. */
    if (via_bind && rmdir(host_abs) < 0)
        return errno_map();
    db_begin_write(fs);
    if (!via_bind) {
        int err = realfs.rmdir(mount, path);
        if (err < 0) {
            db_rollback(fs);
            return err;
        }
    }
    ino_t ino = path_unlink(fs, path);
    db_commit(fs);
    if (via_bind)
        fakefs_record_change(path, FAKEFS_CHANGE_OP_UNLINK);
    inode_check_orphaned(mount, ino);
    fakefs_file_guard_invalidate_aliases();
    return 0;
}

static int fakefs_rename(struct mount *mount, const char *src, const char *dst) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(src) || is_under_readonly_bind_mount(dst))
        return _EROFS;
    char host_src[PATH_MAX], host_dst[PATH_MAX];
    bool src_hook = false, dst_hook = false;
    bool src_bind = bind_mount_translate_path_ex(src, host_src, sizeof(host_src), &src_hook);
    bool dst_bind = bind_mount_translate_path_ex(dst, host_dst, sizeof(host_dst), &dst_hook);
    if (src_bind != dst_bind || src_hook != dst_hook)
        return _EXDEV;
    /* [FEAT-minis-fileguard] Renaming ONTO an existing file replaces (deletes)
     * that file's old contents — the second protected operation, "mv onto".
     * Ask before anything happens, on BOTH the hook-routed (per-session
     * workspace/offloads/…) and bind-mount paths. A rename onto itself (same
     * inode) removes nothing and is not asked about. */
    {
        struct stat dst_sb;
        int dst_rc = (dst_bind || dst_hook)
            ? lstat(host_dst, &dst_sb)
            : fstatat(mount->root_fd, fix_path(dst), &dst_sb, AT_SYMLINK_NOFOLLOW);
        if (dst_rc == 0) {
            bool same = false;
            struct stat src_sb;
            int src_rc = (src_bind || src_hook)
                ? lstat(host_src, &src_sb)
                : fstatat(mount->root_fd, fix_path(src), &src_sb, AT_SYMLINK_NOFOLLOW);
            if (src_rc == 0 && src_sb.st_dev == dst_sb.st_dev && src_sb.st_ino == dst_sb.st_ino)
                same = true;
            if (!same) {
                bool is_dir = (dst_sb.st_mode & S_IFMT) == S_IFDIR;
                if (fakefs_file_guard_should_block(dst, FAKEFS_GUARD_REPLACE, is_dir))
                    return _EPERM;
            }
        }
    }
    if (src_hook) {
        if (rename(host_src, host_dst) < 0)
            return errno_map();
        fakefs_record_change(dst, FAKEFS_CHANGE_OP_RENAME);
        fakefs_file_guard_invalidate_aliases();
        return 0;
    }
    /* [T-ish-bind-host-op-unlocked] Host call first, outside fs->lock. */
    if (src_bind && rename(host_src, host_dst) < 0)
        return errno_map();
    db_begin_write(fs);
    // [T-ish-inode-orphan-pending] `update or replace` overwrites dst's
    // paths row, so the inode dst pointed at loses its last path. Give it
    // the treatment unlink gives — cleanup now if closed, at last close if
    // open — instead of relying on the (now removed) unconditional cleanup
    // at every close, which only ever caught the open case anyway. A rename
    // onto a hard link of itself keeps the path and is left alone.
    inode_t replaced_ino = path_get_inode(fs, dst);
    inode_t src_ino = path_get_inode(fs, src);
    path_rename(fs, src, dst);
    if (replaced_ino != 0 && replaced_ino != src_ino)
        inode_note_orphan(fs, replaced_ino);
    if (!src_bind) {
        int err = realfs.rename(mount, src, dst);
        if (err < 0) {
            db_rollback(fs);
            return err;
        }
    }
    db_commit(fs);
    if (src_bind)
        fakefs_record_change(dst, FAKEFS_CHANGE_OP_RENAME);
    if (replaced_ino != 0 && replaced_ino != src_ino)
        inode_check_orphaned(mount, replaced_ino);
    fakefs_file_guard_invalidate_aliases();
    return 0;
}

static int fakefs_symlink(struct mount *mount, const char *target, const char *link) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(link))
        return _EROFS;
    /* fakefs's symlink model stores the target in a regular file plus an
     * S_IFLNK mode bit in meta.db. Hook-routed paths bypass meta.db, so
     * that representation can't round-trip. Reject the request rather
     * than creating a regular file that future stat/readlink can't
     * recognize as a symlink. */
    char host_chk[PATH_MAX];
    bool _vh = false;
    if (bind_mount_translate_path_ex(link, host_chk, sizeof(host_chk), &_vh) && _vh)
        return _EPERM;
    db_begin_write(fs);
    // create a file containing the target
    int fd = openat(mount->root_fd, fix_path(link), O_WRONLY | O_CREAT | O_EXCL, 0666);
    if (fd < 0) {
        db_rollback(fs);
        return errno_map();
    }
    ssize_t res = write(fd, target, strlen(target));
    close(fd);
    if (res < 0) {
        int saved_errno = errno;
        unlinkat(mount->root_fd, fix_path(link), 0);
        db_rollback(fs);
        errno = saved_errno;
        return errno_map();
    }

    // customize the stat info so it looks like a link
    struct ish_stat ishstat;
    ishstat.mode = S_IFLNK | 0777; // symlinks always have full permissions
    ishstat.uid = current->euid;
    ishstat.gid = current->egid;
    ishstat.rdev = 0;
    path_create(fs, link, &ishstat);
    db_commit(fs);
    return 0;
}

static int fakefs_mknod(struct mount *mount, const char *path, mode_t_ mode, dev_t_ dev) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(path))
        return _EROFS;
    mode_t_ real_mode = 0666;
    if (S_ISBLK(mode) || S_ISCHR(mode) || S_ISSOCK(mode))
        real_mode |= S_IFREG;
    else
        real_mode |= mode & S_IFMT;
    int err = realfs.mknod(mount, path, real_mode, 0);
    if (err < 0 && err != _EEXIST) {
        return err;
    }
    db_begin_write(fs);
    struct ish_stat stat;
    stat.mode = mode;
    stat.uid = current->euid;
    stat.gid = current->egid;
    stat.rdev = 0;
    if (S_ISBLK(mode) || S_ISCHR(mode))
        stat.rdev = dev;
    if (path_get_inode(fs, path) == 0)
        path_create(fs, path, &stat);
    db_commit(fs);
    return 0;
}

static int fakefs_stat(struct mount *mount, const char *path, struct statbuf *fake_stat) {
    ISH_SIGNPOST_SCOPE_BEGIN(fs, "fakefs_stat", _fs_spid);
    struct fakefs_db *fs = &mount->fakefs;
    /* Hook-routed paths bypass meta.db (see fakefs_open). Stat directly
     * against the host file; synthesize mode bits from host's. */
    char host_abs[PATH_MAX];
    bool via_hook = false;
    if (bind_mount_translate_path_ex(path, host_abs, sizeof(host_abs), &via_hook) && via_hook) {
        struct stat host_stat;
        if (stat(host_abs, &host_stat) < 0) {
            ISH_SIGNPOST_SCOPE_END(fs, "fakefs_stat", _fs_spid);
            return errno_map();
        }
        memset(fake_stat, 0, sizeof(*fake_stat));
        /* Must match what fakefs_fstat gets via realfs.fstat/copy_stat, or
         * coreutils' psame_inode(stat, fstat) sees dev mismatch and reports
         * "file was replaced while being copied". */
        fake_stat->dev = dev_fake_from_real(host_stat.st_dev);
        fake_stat->inode = (ino_t)host_stat.st_ino;
        fake_stat->nlink = host_stat.st_nlink;
        fake_stat->blksize = host_stat.st_blksize;
        /* Pick a sensible mode: keep host's S_IFMT, default to 0644/0755. */
        mode_t_ type = host_stat.st_mode & S_IFMT;
        fake_stat->mode = type | (S_ISDIR(host_stat.st_mode) ? 0755 : 0644);
        fake_stat->uid = 0;
        fake_stat->gid = 0;
        fake_stat->size = host_stat.st_size;
        fake_stat->blocks = host_stat.st_blocks;
        fake_stat->mtime = host_stat.st_mtimespec.tv_sec;
        fake_stat->mtime_nsec = host_stat.st_mtimespec.tv_nsec;
        fake_stat->atime = host_stat.st_atimespec.tv_sec;
        fake_stat->atime_nsec = host_stat.st_atimespec.tv_nsec;
        fake_stat->ctime = host_stat.st_ctimespec.tv_sec;
        fake_stat->ctime_nsec = host_stat.st_ctimespec.tv_nsec;
        ISH_SIGNPOST_SCOPE_END(fs, "fakefs_stat", _fs_spid);
        return 0;
    }
    db_begin_read(fs);
    struct ish_stat ishstat;
    ino_t inode;
    if (!path_read_stat(fs, path, &ishstat, &inode)) {
        db_rollback(fs);
        /* Auto-create for bind-mounted paths */
        if (is_under_bind_mount(path)) {
            inode = bind_mount_ensure_inode(fs, mount, path);
            if (inode != 0) {
                db_begin_read(fs);
                path_read_stat(fs, path, &ishstat, &inode);
                db_commit(fs);
                int err = realfs.stat(mount, path, fake_stat);
                if (err < 0)
                    return err;
                fake_stat->inode = inode;
                fake_stat->mode = ishstat.mode;
                fake_stat->uid = ishstat.uid;
                fake_stat->gid = ishstat.gid;
                fake_stat->rdev = ishstat.rdev;
                return 0;
            }
        }
        return _ENOENT;
    }
    int err;
    char host_stat_path[PATH_MAX];
    if (bind_mount_translate_path(path, host_stat_path, sizeof(host_stat_path))) {
        /* For bind-mounted paths, stat the host path directly to avoid
         * AT_SYMLINK_NOFOLLOW returning symlink stats instead of dir stats.
         * [T-ish-bind-host-op-unlocked] The meta.db row is already read;
         * release fs->lock before touching the host (File Provider paths). */
        db_commit(fs);
        struct stat real_stat;
        if (stat(host_stat_path, &real_stat) < 0)
            return errno_map();
        /* Copy basic fields from real stat */
        fake_stat->size = real_stat.st_size;
        fake_stat->nlink = real_stat.st_nlink;
        fake_stat->atime = real_stat.st_atimespec.tv_sec;
        fake_stat->mtime = real_stat.st_mtimespec.tv_sec;
        fake_stat->ctime = real_stat.st_ctimespec.tv_sec;
        err = 0;
    } else {
        err = realfs.stat(mount, path, fake_stat);
        db_commit(fs);
    }
    if (err < 0)
        return err;
    fake_stat->inode = inode;
    fake_stat->mode = ishstat.mode;
    fake_stat->uid = ishstat.uid;
    fake_stat->gid = ishstat.gid;
    fake_stat->rdev = ishstat.rdev;
    ISH_SIGNPOST_SCOPE_END(fs, "fakefs_stat", _fs_spid);
    return 0;
}

static int fakefs_fstat(struct fd *fd, struct statbuf *fake_stat) {
    struct fakefs_db *fs = &fd->mount->fakefs;
    int err = realfs.fstat(fd, fake_stat);
    if (err < 0)
        return err;
    // [T-ish-exec-fewer-meta-txns] The row fakefs_open read a moment ago,
    // consumed once (see struct fd).
    if (fd->fake_open_stat.valid) {
        fd->fake_open_stat.valid = false;
        fake_stat->inode = fd->fake_inode;
        fake_stat->mode = fd->fake_open_stat.mode;
        fake_stat->uid = fd->fake_open_stat.uid;
        fake_stat->gid = fd->fake_open_stat.gid;
        fake_stat->rdev = fd->fake_open_stat.rdev;
        return 0;
    }
    db_begin_read(fs);
    struct ish_stat ishstat;
    if (!inode_read_stat_if_exist(fs, fd->fake_inode, &ishstat)) {
        db_rollback(fs);
        /* meta.db row missing. If the fd's path resolves through the
         * path-translate hook, the missing row is by design (hook-routed
         * paths bypass meta.db, see fakefs_open). Trust the realfs.fstat
         * result and synthesize sensible mode bits. Otherwise propagate the
         * ENOENT so unrelated bugs aren't masked. */
        char fd_path[MAX_PATH];
        if (realfs_getpath(fd, fd_path) == 0) {
            char host_chk[PATH_MAX];
            bool via_hook = false;
            if (bind_mount_translate_path_ex(fd_path, host_chk, sizeof(host_chk), &via_hook) && via_hook) {
                mode_t_ type = fake_stat->mode & S_IFMT;
                fake_stat->mode = type | (S_ISDIR(fake_stat->mode) ? 0755 : 0644);
                fake_stat->uid = 0;
                fake_stat->gid = 0;
                fake_stat->rdev = 0;
                return 0;
            }
        }
        return _ENOENT;
    }
    db_commit(fs);
    fake_stat->inode = fd->fake_inode;
    fake_stat->mode = ishstat.mode;
    fake_stat->uid = ishstat.uid;
    fake_stat->gid = ishstat.gid;
    fake_stat->rdev = ishstat.rdev;
    return 0;
}

static void fake_stat_setattr(struct ish_stat *ishstat, struct attr attr) {
    switch (attr.type) {
        case attr_uid:
            ishstat->uid = attr.uid;
            break;
        case attr_gid:
            ishstat->gid = attr.gid;
            break;
        case attr_mode:
            ishstat->mode = (ishstat->mode & S_IFMT) | (attr.mode & ~S_IFMT);
            break;
        case attr_size:
            die("attr_size should be handled by realfs");
    }
}

static int fakefs_setattr(struct mount *mount, const char *path, struct attr attr) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(path))
        return _EROFS;
    /* [R19.4] truncate(2) on an existing regular file in a protected folder
     * asks the host before the size is changed. (ftruncate(2) needs a fd
     * opened for writing, which the open guard above has already asked about.) */
    if (attr.type == attr_size &&
        fakefs_file_guard_truncate_verdict(mount, path) == FAKEFS_GUARD_DENY)
        return _EPERM;
    /* Hook-routed paths bypass meta.db (see fakefs_open). Apply size and
     * mode/owner changes directly on the host abs path; ignore the meta.db
     * side. For non-size attrs we use host syscalls so callers get a real
     * effect (or a real EPERM) rather than silent no-op or a meta.db die. */
    char host_abs_chk[PATH_MAX];
    bool _via_hook = false;
    if (bind_mount_translate_path_ex(path, host_abs_chk, sizeof(host_abs_chk), &_via_hook) && _via_hook) {
        int err = 0;
        switch (attr.type) {
            case attr_size:
                if (truncate(host_abs_chk, attr.size) < 0)
                    return errno_map();
                return 0;
            case attr_mode:
                if (chmod(host_abs_chk, attr.mode) < 0)
                    return errno_map();
                return 0;
            case attr_uid:
            case attr_gid:
                /* iSH runs as a non-root iOS app; host chown will EPERM.
                 * Match realfs_setattr's silent-on-EPERM behaviour. */
                return 0;
            default:
                return 0;
        }
        (void)err;
    }
    if (attr.type == attr_size)
        return realfs.setattr(mount, path, attr);
    db_begin_read(fs);
    struct ish_stat ishstat;
    ino_t inode;
    if (!path_read_stat(fs, path, &ishstat, &inode)) {
        db_rollback(fs);
        /* Auto-create for bind-mounted paths */
        if (is_under_bind_mount(path)) {
            inode = bind_mount_ensure_inode(fs, mount, path);
            if (inode != 0) {
                db_begin_read(fs);
                path_read_stat(fs, path, &ishstat, &inode);
                fake_stat_setattr(&ishstat, attr);
                inode_write_stat(fs, inode, &ishstat);
                db_commit(fs);
                return 0;
            }
        }
        return _ENOENT;
    }
    fake_stat_setattr(&ishstat, attr);
    inode_write_stat(fs, inode, &ishstat);
    db_commit(fs);
    return 0;
}

static int fakefs_fsetattr(struct fd *fd, struct attr attr) {
    struct fakefs_db *fs = &fd->mount->fakefs;
    if (attr.type == attr_size) {
        /* [R19.5/R19.6] ftruncate on an unsettled fd (or a settled fd that is
         * now a protected hard-link alias) re-checks before the size change. */
        if (!fakefs_file_guard_before_ftruncate(fd))
            return _EPERM;
        return realfs.fsetattr(fd, attr);
    }
    /* If this fd was opened on a hook-routed path, its fake_inode is the
     * host inode and won't be in meta.db. Detect that by probing meta.db;
     * if absent, apply attr directly to the host fd. */
    db_begin_read(fs);
    struct ish_stat ishstat;
    bool in_meta = inode_read_stat_if_exist(fs, fd->fake_inode, &ishstat);
    db_commit(fs);
    if (!in_meta) {
        switch (attr.type) {
            case attr_mode:
                if (fchmod(fd->real_fd, attr.mode) < 0)
                    return errno_map();
                return 0;
            case attr_uid:
            case attr_gid:
                return 0;  /* host EPERM expected; ignore (matches realfs) */
            default:
                return 0;
        }
    }
    db_begin_write(fs);
    fake_stat_setattr(&ishstat, attr);
    inode_write_stat(fs, fd->fake_inode, &ishstat);
    db_commit(fs);
    return 0;
}

static int fakefs_mkdir(struct mount *mount, const char *path, mode_t_ mode) {
    struct fakefs_db *fs = &mount->fakefs;
    if (is_under_readonly_bind_mount(path))
        return _EROFS;
    char host_abs[PATH_MAX];
    bool via_hook = false;
    bool via_bind = bind_mount_translate_path_ex(path, host_abs, sizeof(host_abs), &via_hook);
    if (via_hook) {
        if (mkdir(host_abs, 0777) < 0)
            return errno_map();
        fakefs_record_change(path, FAKEFS_CHANGE_OP_WRITE);
        return 0;
    }
    /* [T-ish-bind-host-op-unlocked] Host call first, outside fs->lock. */
    if (via_bind && mkdir(host_abs, 0777) < 0)
        return errno_map();
    db_begin_write(fs);
    if (!via_bind) {
        int err = realfs.mkdir(mount, path, 0777);
        if (err < 0) {
            db_rollback(fs);
            return err;
        }
    }
    struct ish_stat ishstat;
    ishstat.mode = mode | S_IFDIR;
    ishstat.uid = current->euid;
    ishstat.gid = current->egid;
    ishstat.rdev = 0;
    path_create(fs, path, &ishstat);
    db_commit(fs);
    if (via_bind)
        fakefs_record_change(path, FAKEFS_CHANGE_OP_WRITE);
    return 0;
}

static ssize_t file_readlink(struct mount *mount, const char *path, char *buf, size_t bufsize) {
    // broken symlinks can't be included in an iOS app or else Xcode craps out
    int fd = openat(mount->root_fd, fix_path(path), O_RDONLY);
    if (fd < 0)
        return errno_map();
    int err = read(fd, buf, bufsize);
    close(fd);
    if (err < 0)
        return errno_map();
    return err;
}

static ssize_t fakefs_readlink(struct mount *mount, const char *path, char *buf, size_t bufsize) {
    struct fakefs_db *fs = &mount->fakefs;
    db_begin_read(fs);
    struct ish_stat ishstat;
    if (!path_read_stat(fs, path, &ishstat, NULL)) {
        db_rollback(fs);
        return _ENOENT;
    }
    if (!S_ISLNK(ishstat.mode)) {
        db_rollback(fs);
        return _EINVAL;
    }
    ssize_t err = realfs.readlink(mount, path, buf, bufsize);
    if (err == _EINVAL)
        err = file_readlink(mount, path, buf, bufsize);
    db_commit(fs);
    return err;
}

static int fakefs_readdir(struct fd *fd, struct dir_entry *entry) {
    assert(fd->ops == &fakefs_fdops);
    int res;
retry:
    res = realfs_fdops.readdir(fd, entry);
    if (res <= 0)
        return res;

    // this is annoying
    char entry_path[MAX_PATH + 1];
    realfs_getpath(fd, entry_path);

    /* [T-ios-log-verbose-tier] Per-ENTRY trace, gated on the app's Verbose
     * level. Unconditional it produced 1.68 M lines / 183 MB in one day from
     * only 549 distinct paths — one line per directory entry, "." and ".."
     * included. Still valuable when chasing a bind-mount bug, so it is kept
     * behind the gate rather than deleted. */
    if (ish_verbose_trace_enabled &&
        (strstr(entry_path, "minis") != NULL || strstr(entry_path, "Library/MinisChat") != NULL))
        fprintf(stderr, "fakefs_readdir: getpath=\"%s\" entry=\"%s\"\n", entry_path, entry->name);

    if (strcmp(entry->name, "..") == 0) {
        if (strcmp(entry_path, "") != 0) {
            *strrchr(entry_path, '/') = '\0';
        }
    } else if (strcmp(entry->name, ".") != 0) {
        // god I don't know what to do if this would overflow
        strcat(entry_path, "/");
        strcat(entry_path, entry->name);
    }

    /* Hook-routed entries are not in meta.db by design (see fakefs_open).
     * Keep the inode that realfs_readdir gave us (it came straight from the
     * host directory, so it's stable for the duration of the open fd). */
    char host_check[PATH_MAX];
    bool entry_via_hook = false;
    bind_mount_translate_path_ex(entry_path, host_check, sizeof(host_check), &entry_via_hook);
    if (entry_via_hook) {
        return res;
    }

    struct fakefs_db *fs = &fd->mount->fakefs;
    db_begin_read(fs);
    entry->inode = path_get_inode(fs, entry_path);
    db_commit(fs);

    if (entry->inode == 0) {
        /* Auto-create for bind-mounted paths */
        if (is_under_bind_mount(entry_path)) {
            entry->inode = bind_mount_ensure_inode(fs, fd->mount, entry_path);
        }
        /* Still no inode? Skip this entry to avoid crashes */
        if (entry->inode == 0)
            goto retry;
    }
    return res;
}

static struct fd_ops fakefs_fdops;
static void __attribute__((constructor)) init_fake_fdops() {
    fakefs_fdops = realfs_fdops;
    fakefs_fdops.readdir = fakefs_readdir;
    /* [R19.5] First write / pwrite on an unsettled fd re-checks the FileGuard. */
    fakefs_fdops.write = fakefs_write;
    fakefs_fdops.pwrite = fakefs_pwrite;
    /* [R19.6] Writable shared mappings must be checked before they exist. */
    fakefs_fdops.mmap = fakefs_mmap;
    fakefs_hook_fdops = realfs_fdops;
    fakefs_hook_fdops.write = fakefs_write;
    fakefs_hook_fdops.pwrite = fakefs_pwrite;
    fakefs_hook_fdops.mmap = fakefs_mmap;
}

/* ===== Public Bind Mount API ===== */

/* Create a relative symlink at root_fd/host_link -> host_path.
 * Computes a relative target so openat() can follow the symlink
 * without escaping the sandbox (absolute symlinks fail on iOS). */
static int create_relative_symlink(int root_fd, const char *host_link,
                                    const char *host_path) {
    /* Get the absolute path of root_fd (F_GETPATH resolves symlinks,
     * e.g. /var -> /private/var on iOS) */
    char root_abs[PATH_MAX];
    if (fcntl(root_fd, F_GETPATH, root_abs) != 0) {
        fprintf(stderr, "create_relative_symlink: F_GETPATH failed\n");
        /* Fall back to absolute symlink */
        return symlinkat(host_path, root_fd, host_link);
    }

    /* Resolve host_path too, so both paths use the same prefix
     * (e.g. both /private/var/... instead of mixing /var/... and /private/var/...) */
    char host_real[PATH_MAX];
    if (realpath(host_path, host_real) == NULL) {
        fprintf(stderr, "create_relative_symlink: realpath(%s) failed, falling back\n", host_path);
        return symlinkat(host_path, root_fd, host_link);
    }

    /* Build the absolute path of the symlink's parent directory */
    char link_abs[PATH_MAX];
    snprintf(link_abs, sizeof(link_abs), "%s/%s", root_abs, host_link);
    /* Strip the last component to get the parent dir */
    char *last_slash = strrchr(link_abs, '/');
    if (last_slash) *last_slash = '\0';

    /* Compute relative path from link parent dir to host_path */
    char rel_target[PATH_MAX];
    compute_relative_path(link_abs, host_real, rel_target, sizeof(rel_target));

    fprintf(stderr, "create_relative_symlink: \"%s\" -> \"%s\" (relative: \"%s\")\n",
            host_link, host_path, rel_target);

    return symlinkat(rel_target, root_fd, host_link);
}

/* Recursively remove a directory tree relative to dir_fd.
 * Handles non-empty directories that unlinkat(AT_REMOVEDIR) can't delete. */
static void remove_tree_at(int dir_fd, const char *path) {
    int fd = openat(dir_fd, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) {
        /* Not a directory or doesn't exist — try plain unlink */
        unlinkat(dir_fd, path, 0);
        return;
    }
    DIR *dir = fdopendir(fd);
    if (!dir) {
        close(fd);
        unlinkat(dir_fd, path, 0);
        return;
    }
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0)
            continue;
        if (ent->d_type == DT_DIR) {
            remove_tree_at(dirfd(dir), ent->d_name);
        } else {
            unlinkat(dirfd(dir), ent->d_name, 0);
        }
    }
    closedir(dir); /* also closes fd */
    unlinkat(dir_fd, path, AT_REMOVEDIR);
}

int fakefs_bind_mount(const char *linux_path, const char *host_path, bool read_only) {
    fprintf(stderr, "fakefs_bind_mount: ENTER linux_path=\"%s\" (len=%zu) host_path=\"%s\" (len=%zu) read_only=%d\n",
            linux_path, strlen(linux_path), host_path, strlen(host_path), read_only ? 1 : 0);

    if (g_fakefs_mount == NULL) {
        fprintf(stderr, "fakefs_bind_mount: FAIL g_fakefs_mount is NULL\n");
        return _ENODEV;
    }

    const char *fixed = fix_path(linux_path);
    fprintf(stderr, "fakefs_bind_mount: fix_path(\"%s\") => \"%s\" (len=%zu)\n",
            linux_path, fixed, strlen(fixed));

    /* Log root_fd info for context */
    {
        char fd_path[PATH_MAX];
        if (fcntl(g_fakefs_mount->root_fd, F_GETPATH, fd_path) == 0) {
            fprintf(stderr, "fakefs_bind_mount: root_fd=%d path=\"%s\"\n",
                    g_fakefs_mount->root_fd, fd_path);
        } else {
            fprintf(stderr, "fakefs_bind_mount: root_fd=%d (F_GETPATH failed)\n",
                    g_fakefs_mount->root_fd);
        }
    }

    /* Verify host path exists (directory or regular file) */
    struct stat st;
    if (stat(host_path, &st) < 0) {
        fprintf(stderr, "fakefs_bind_mount: FAIL host_path does not exist\n");
        return _ENOENT;
    }
    bool is_file_mount = S_ISREG(st.st_mode);
    if (!S_ISDIR(st.st_mode) && !is_file_mount) {
        fprintf(stderr, "fakefs_bind_mount: FAIL host_path is neither a dir nor a regular file\n");
        return _ENOENT;
    }

    /* Resolve symlinks in host_path so it matches what F_GETPATH returns.
     * e.g. ~/Library/GroupContainersAlias/... -> ~/Library/Group Containers/... */
    char resolved_host[PATH_MAX];
    if (realpath(host_path, resolved_host) != NULL)
        host_path = resolved_host;

    /* Compute the meta.db mode for the top-level mount point based on whether
     * the mount is read-only and whether it's a file or directory. */
    uint32_t dir_mode = read_only ? 0555 : 0755;
    uint32_t file_mode = read_only ? 0444 : 0644;
    uint32_t top_mode = is_file_mount ? (S_IFREG | file_mode) : (S_IFDIR | dir_mode);

    /* Check if already mounted at this path — update if host_path or mode changed */
    for (int i = 0; i < FAKEFS_MAX_BIND_MOUNTS; i++) {
        if (g_bind_mounts[i].active &&
            strcmp(g_bind_mounts[i].path, linux_path) == 0) {
            bool host_changed = strcmp(g_bind_mounts[i].host_path, host_path) != 0;
            /* Always refresh the read-only flag — the user may have flipped
             * writability in Settings without changing anything else. */
            g_bind_mounts[i].read_only = read_only;

            /* Always refresh the meta.db mode — the read-only flag may have
             * flipped even if host_path is unchanged (e.g. user toggled
             * writability in Settings). */
            {
                struct fakefs_db *fs = &g_fakefs_mount->fakefs;
                db_begin_write(fs);
                inode_t existing = path_get_inode(fs, linux_path);
                if (existing != 0) {
                    struct ish_stat prev;
                    if (inode_read_stat_if_exist(fs, existing, &prev)) {
                        prev.mode = top_mode;
                        inode_write_stat(fs, existing, &prev);
                        fprintf(stderr, "fakefs_bind_mount: slot[%d] updated meta.db mode to 0%o\n",
                                i, top_mode & 07777);
                    }
                } else {
                    struct ish_stat ishstat = {
                        .mode = top_mode, .uid = 0, .gid = 0, .rdev = 0
                    };
                    path_create(fs, linux_path, &ishstat);
                    fprintf(stderr, "fakefs_bind_mount: slot[%d] created meta.db entry with mode 0%o\n",
                            i, top_mode & 07777);
                }
                db_commit(fs);
            }

            if (!host_changed) {
                fprintf(stderr, "fakefs_bind_mount: slot[%d] already mounted with same host_path, mode refreshed\n", i);
                return 0;
            }
            /* host_path changed (e.g. session switch) — update slot and symlink */
            fprintf(stderr, "fakefs_bind_mount: slot[%d] host_path changed from \"%s\" to \"%s\"\n",
                    i, g_bind_mounts[i].host_path, host_path);
            strlcpy(g_bind_mounts[i].host_path, host_path,
                    sizeof(g_bind_mounts[i].host_path));
            g_bind_mounts[i].host_path_len = strlen(host_path);

            char host_link[PATH_MAX];
            snprintf(host_link, sizeof(host_link), "%s", fix_path(linux_path));
            fprintf(stderr, "fakefs_bind_mount: slot[%d] UPDATE symlink: host_link=\"%s\" -> host_path=\"%s\" (root_fd=%d)\n",
                    i, host_link, host_path, g_fakefs_mount->root_fd);
            /* Remove whatever is at the path (file, symlink, or directory tree) */
            remove_tree_at(g_fakefs_mount->root_fd, host_link);
            int err = create_relative_symlink(g_fakefs_mount->root_fd, host_link, host_path);
            fprintf(stderr, "fakefs_bind_mount: slot[%d] symlinkat returned %d (errno=%d)\n", i, err, err < 0 ? errno : 0);
            if (err < 0) {
                g_bind_mounts[i].active = false;
                return _EINVAL;
            }
            return 0;
        }
    }

    /* Find a free slot */
    for (int i = 0; i < FAKEFS_MAX_BIND_MOUNTS; i++) {
        if (!g_bind_mounts[i].active) {
            fprintf(stderr, "fakefs_bind_mount: using free slot[%d]\n", i);
            strlcpy(g_bind_mounts[i].path, linux_path,
                    sizeof(g_bind_mounts[i].path));
            g_bind_mounts[i].path_len = strlen(linux_path);
            strlcpy(g_bind_mounts[i].host_path, host_path,
                    sizeof(g_bind_mounts[i].host_path));
            g_bind_mounts[i].host_path_len = strlen(host_path);
            g_bind_mounts[i].active = true;
            g_bind_mounts[i].read_only = read_only;

            /* Create symlink on host: data/<linux_path> -> <host_path>
             * First remove any existing file/dir at the path (may be non-empty) */
            char host_link[PATH_MAX];
            snprintf(host_link, sizeof(host_link), "%s", fix_path(linux_path));

            fprintf(stderr, "fakefs_bind_mount: slot[%d] NEW symlink: host_link=\"%s\" -> host_path=\"%s\" (root_fd=%d)\n",
                    i, host_link, host_path, g_fakefs_mount->root_fd);

            /* Remove whatever is at the path (file, symlink, or directory tree) */
            remove_tree_at(g_fakefs_mount->root_fd, host_link);

            /* Create the symlink (relative path to avoid iOS sandbox issues) */
            int err = create_relative_symlink(g_fakefs_mount->root_fd, host_link, host_path);
            fprintf(stderr, "fakefs_bind_mount: slot[%d] symlinkat returned %d (errno=%d)\n", i, err, err < 0 ? errno : 0);
            if (err < 0) {
                g_bind_mounts[i].active = false;
                return _EINVAL;
            }

            /* Verify the symlink was created correctly */
            char readbuf[PATH_MAX];
            ssize_t rlen = readlinkat(g_fakefs_mount->root_fd, host_link, readbuf, sizeof(readbuf) - 1);
            if (rlen > 0) {
                readbuf[rlen] = '\0';
                fprintf(stderr, "fakefs_bind_mount: slot[%d] VERIFY readlinkat(\"%s\") => \"%s\"\n", i, host_link, readbuf);
            } else {
                fprintf(stderr, "fakefs_bind_mount: slot[%d] VERIFY readlinkat(\"%s\") FAILED (errno=%d)\n", i, host_link, errno);
            }

            /* Ensure the mount point exists in meta.db (dir or file), with the
             * correct mode based on the read_only flag. If an entry already
             * exists from a previous run we rewrite the mode so the read-only
             * state always matches what Settings says. */
            struct fakefs_db *fs = &g_fakefs_mount->fakefs;
            db_begin_write(fs);
            inode_t ino = path_get_inode(fs, linux_path);
            if (ino == 0) {
                struct ish_stat ishstat = {
                    .mode = top_mode, .uid = 0, .gid = 0, .rdev = 0
                };
                path_create(fs, linux_path, &ishstat);
                fprintf(stderr, "fakefs_bind_mount: slot[%d] created meta.db entry for \"%s\" mode=0%o\n",
                        i, linux_path, top_mode & 07777);
            } else {
                struct ish_stat prev;
                if (inode_read_stat_if_exist(fs, ino, &prev)) {
                    prev.mode = top_mode;
                    inode_write_stat(fs, ino, &prev);
                }
                fprintf(stderr, "fakefs_bind_mount: slot[%d] meta.db entry refreshed for \"%s\" (inode=%lld) mode=0%o\n",
                        i, linux_path, (long long)ino, top_mode & 07777);
            }
            db_commit(fs);

            return 0;
        }
    }

    fprintf(stderr, "fakefs_bind_mount: FAIL no free slots (max=%d)\n", FAKEFS_MAX_BIND_MOUNTS);
    return _ENOMEM; /* no free slots */
}

int fakefs_bind_unmount(const char *linux_path) {
    if (g_fakefs_mount == NULL)
        return _ENODEV;

    for (int i = 0; i < FAKEFS_MAX_BIND_MOUNTS; i++) {
        if (g_bind_mounts[i].active &&
            strcmp(g_bind_mounts[i].path, linux_path) == 0) {
            g_bind_mounts[i].active = false;

            /* Remove the symlink */
            char host_link[PATH_MAX];
            snprintf(host_link, sizeof(host_link), "%s", fix_path(linux_path));
            unlinkat(g_fakefs_mount->root_fd, host_link, 0);

            return 0;
        }
    }

    return _ENOENT;
}

static int fakefs_mount(struct mount *mount) {
    char db_path[PATH_MAX];
    strcpy(db_path, mount->source);
    char *basename = strrchr(db_path, '/') + 1;
    assert(strcmp(basename, "data") == 0);
    strcpy(basename, "meta.db");

    // do this now so rebuilding can use root_fd
    int err = realfs.mount(mount);
    if (err < 0)
        return err;

    err = fake_db_init(&mount->fakefs, db_path, mount->root_fd);
    if (err < 0)
        return err;

    /* Store global reference for bind mount API */
    g_fakefs_mount = mount;
    memset(g_bind_mounts, 0, sizeof(g_bind_mounts));
    fakefs_file_guard_invalidate_aliases();

    return 0;
}

static int fakefs_umount(struct mount *mount) {
    int err = fake_db_deinit(&mount->fakefs);
    if (err != SQLITE_OK) {
        printk("sqlite failed to close: %d\n", err);
    }
    fakefs_file_guard_invalidate_aliases();
    /* return realfs.umount(mount); */
    return 0;
}

static void fakefs_inode_orphaned(struct mount *mount, ino_t inode) {
    struct fakefs_db *fs = &mount->fakefs;
    db_begin_write(fs);
    sqlite3_bind_int64(fs->stmt.try_cleanup_inode, 1, inode);
    db_exec_reset(fs, fs->stmt.try_cleanup_inode);
    inode_clear_orphan(fs, inode);
    db_commit(fs);
}

const struct fs_ops fakefs = {
    .name = "fake", .magic = 0x66616b65,
    .mount = fakefs_mount,
    .umount = fakefs_umount,
    .statfs = realfs_statfs,
    .open = fakefs_open,
    .readlink = fakefs_readlink,
    .link = fakefs_link,
    .unlink = fakefs_unlink,
    .rename = fakefs_rename,
    .symlink = fakefs_symlink,
    .mknod = fakefs_mknod,

    .close = realfs_close,
    .stat = fakefs_stat,
    .fstat = fakefs_fstat,
    .flock = realfs_flock,
    .setattr = fakefs_setattr,
    .fsetattr = fakefs_fsetattr,
    .getpath = realfs_getpath,
    .utime = realfs_utime,

    .mkdir = fakefs_mkdir,
    .rmdir = fakefs_rmdir,

    .inode_orphaned = fakefs_inode_orphaned,
};

bool fakefs_bind_mount_translate_path(const char *path, char *out_path, size_t out_size) {
    return bind_mount_translate_path(path, out_path, out_size);
}

/* ===== Bind-mount file change notifications =====
 *
 * Lock-protected ring buffer collects (linux_path, op, timestamp) events
 * from realfs hot paths. A dispatch_source coalesces wakeups for a serial
 * consumer queue; the registered handler drains the ring in batches.
 *
 * Ring full → drop oldest event and bump g_dropped_count (observable via
 * fakefs_change_dropped_count()). The producer side is bounded:
 *   lock + memcpy(linux_path, ~64B avg) + atomic_store + merge_data
 * which on Apple Silicon measures around 150–250ns.
 *
 * Implementation is Apple-only: it relies on GCD (dispatch sources),
 * Clang blocks (Block_copy / Block_release), os_unfair_lock and mach
 * time. On non-Apple builds (Linux / x86 iSH), the public API still
 * resolves at link time but every entry point is a no-op so the host
 * never observes events. This matches the upstream iSH stance of
 * keeping fs/fake.c portable while letting Apple-side ports layer
 * platform features on top.
 */

#if defined(__APPLE__)

#define FAKEFS_CHANGE_RING_SIZE 1024  /* must be power of two */

static struct fakefs_change_event g_change_ring[FAKEFS_CHANGE_RING_SIZE];
static _Atomic uint64_t g_change_head = 0;  /* next write slot */
static _Atomic uint64_t g_change_tail = 0;  /* next read slot */
static os_unfair_lock g_change_ring_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic uint64_t g_change_dropped = 0;

static dispatch_queue_t g_change_consumer_queue = NULL;
static dispatch_source_t g_change_consumer_source = NULL;
static fakefs_change_handler_t g_change_handler = NULL;

/* Drain up to `max` events from the ring into `out`. Returns count drained.
 * Called only on the consumer queue. */
static int fakefs_change_drain(struct fakefs_change_event *out, int max) {
    int n = 0;
    os_unfair_lock_lock(&g_change_ring_lock);
    uint64_t head = atomic_load_explicit(&g_change_head, memory_order_acquire);
    uint64_t tail = atomic_load_explicit(&g_change_tail, memory_order_relaxed);
    while (tail < head && n < max) {
        out[n++] = g_change_ring[tail & (FAKEFS_CHANGE_RING_SIZE - 1)];
        tail++;
    }
    atomic_store_explicit(&g_change_tail, tail, memory_order_release);
    os_unfair_lock_unlock(&g_change_ring_lock);
    return n;
}

void fakefs_record_change(const char *linux_path, int op) {
    if (g_change_consumer_source == NULL || linux_path == NULL)
        return;

    os_unfair_lock_lock(&g_change_ring_lock);
    uint64_t head = atomic_load_explicit(&g_change_head, memory_order_relaxed);
    uint64_t tail = atomic_load_explicit(&g_change_tail, memory_order_acquire);
    if (head - tail >= FAKEFS_CHANGE_RING_SIZE) {
        /* Full — drop oldest. */
        atomic_store_explicit(&g_change_tail, tail + 1, memory_order_release);
        atomic_fetch_add_explicit(&g_change_dropped, 1, memory_order_relaxed);
    }
    struct fakefs_change_event *slot = &g_change_ring[head & (FAKEFS_CHANGE_RING_SIZE - 1)];
    strlcpy(slot->linux_path, linux_path, sizeof(slot->linux_path));
    slot->op = op;
    slot->timestamp_ns = (int64_t)mach_absolute_time();
    slot->fs_context = (current != NULL && current->group != NULL)
        ? current->group->fs_context : 0;
    atomic_store_explicit(&g_change_head, head + 1, memory_order_release);
    os_unfair_lock_unlock(&g_change_ring_lock);

    dispatch_source_merge_data(g_change_consumer_source, 1);
}

void fakefs_install_change_consumer(fakefs_change_handler_t handler) {
    if (handler == NULL)
        return;
    if (g_change_consumer_source != NULL) {
        /* Replace handler — supported but unusual. */
        if (g_change_handler) Block_release(g_change_handler);
        g_change_handler = Block_copy(handler);
        return;
    }

    g_change_handler = Block_copy(handler);
    g_change_consumer_queue = dispatch_queue_create(
        "com.openminis.ish.fakechange", DISPATCH_QUEUE_SERIAL);
    g_change_consumer_source = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, g_change_consumer_queue);

    dispatch_source_set_event_handler(g_change_consumer_source, ^{
        struct fakefs_change_event batch[64];
        int n;
        while ((n = fakefs_change_drain(batch, 64)) > 0) {
            if (g_change_handler) g_change_handler(batch, n);
            if (n < 64) break;  /* drained everything */
        }
    });
    dispatch_resume(g_change_consumer_source);
}

uint64_t fakefs_change_dropped_count(void) {
    return atomic_load_explicit(&g_change_dropped, memory_order_relaxed);
}

#else /* !__APPLE__ — non-Apple stubs.
       *
       * The host (Swift / ObjC) bridge that consumes these events only
       * exists on Apple. On Linux / x86 iSH builds we still need the
       * three symbols to resolve at link time (callers in fs/fake.c and
       * fs/real.c invoke them unconditionally), but they must do
       * nothing — no ring buffer, no consumer queue, no host wakeups. */

void fakefs_record_change(const char *linux_path, int op) {
    (void)linux_path; (void)op;
}

void fakefs_install_change_consumer(fakefs_change_handler_t handler) {
    (void)handler;
}

uint64_t fakefs_change_dropped_count(void) {
    return 0;
}

#endif /* __APPLE__ */
