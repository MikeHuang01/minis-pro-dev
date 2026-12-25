//
//  ISHTTYOutputQueue.h
//  MinisApp
//
//  [R19.6 E4] Bounded producer/consumer byte queue between iSH TTY writers
//  and the main-queue terminal consumer.
//
//  Why this exists
//  ---------------
//  `ish_tty_write` used to copy every write into a fresh block and
//  `dispatch_async` it to the main queue, then return immediately. A fast
//  guest producer (`yes`, `cat` of a big file, a build log) could therefore
//  enqueue an unbounded number of blocks ahead of the main thread; the only
//  limits were downstream (the staging buffer's 64 MiB spool + drop-oldest).
//  That is a bounded *buffer*, not producer backpressure.
//
//  This queue is the bounded hand-off:
//    * Fixed-capacity byte ring (no allocation on the hot path).
//    * `mayBlock == true` (guest writers on their own worker threads) wait on
//      a condition variable while the queue is at/above `highWatermark`. The
//      main-queue consumer's `pop` broadcasts when it falls below it, so a
//      producer can never outrun the UI by more than the watermark.
//    * `mayBlock == false` (the main thread itself, TTY echo, O_NONBLOCK
//      writers) NEVER waits: if the ring is full the OLDEST queued bytes are
//      dropped and counted. The main thread is the consumer, so blocking
//      there would deadlock.
//    * `interrupt` wakes blocked producers and makes them return -1 once
//      (EINTR) without closing the queue: used when the output callback is
//      installed/cleared (terminal VM created or destroyed).
//    * `cancel` closes the queue and wakes producers (-1); `reopen` accepts
//      pushes again; `reset` additionally discards queued bytes (new boot).
//    * `pop_utf8` never splits a multi-byte UTF-8 sequence across two chunks
//      while more bytes are queued, so text decoding (command capture) sees
//      whole characters. The raw-byte path is unchanged.
//
//  Header-only on purpose: `ISHKernel.m` includes it directly, and the
//  standalone C harness in MinisTests/Standalone compiles the SAME code
//  without needing the iOS build. No Foundation / UIKit / iSH headers.
//

#ifndef ISH_TTY_OUTPUT_QUEUE_H
#define ISH_TTY_OUTPUT_QUEUE_H

#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ish_tty_output_queue {
    pthread_mutex_t lock;
    pthread_cond_t space;
    uint8_t *ring;
    size_t capacity;
    size_t highWatermark;
    size_t head;
    size_t count;
    uint64_t generation;
    uint64_t droppedBytes;
    uint64_t enqueuedBytes;
    uint64_t consumedBytes;
    bool closed;
    bool initialised;
} ish_tty_output_queue_t;

/// Allocate the ring and initialise the lock/condition. `highWatermark` is
/// clamped to 1...capacity. Returns false on allocation failure.
static inline bool ish_tty_output_queue_init(ish_tty_output_queue_t *q,
                                             size_t capacity,
                                             size_t highWatermark) {
    if (q == NULL || capacity == 0) return false;
    memset(q, 0, sizeof(*q));
    q->ring = (uint8_t *)malloc(capacity);
    if (q->ring == NULL) return false;
    if (pthread_mutex_init(&q->lock, NULL) != 0) {
        free(q->ring);
        q->ring = NULL;
        return false;
    }
    if (pthread_cond_init(&q->space, NULL) != 0) {
        pthread_mutex_destroy(&q->lock);
        free(q->ring);
        q->ring = NULL;
        return false;
    }
    q->capacity = capacity;
    if (highWatermark == 0) highWatermark = 1;
    if (highWatermark > capacity) highWatermark = capacity;
    q->highWatermark = highWatermark;
    q->initialised = true;
    return true;
}

/// Wake every blocked producer and mark the queue closed. Queued bytes stay
/// readable by the consumer; new pushes fail until `reopen`/`reset`.
static inline void ish_tty_output_queue_cancel(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return;
    pthread_mutex_lock(&q->lock);
    q->closed = true;
    q->generation += 1;
    pthread_cond_broadcast(&q->space);
    pthread_mutex_unlock(&q->lock);
}

/// Accept pushes again after `cancel` (does not discard queued bytes).
static inline void ish_tty_output_queue_reopen(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return;
    pthread_mutex_lock(&q->lock);
    q->closed = false;
    pthread_cond_broadcast(&q->space);
    pthread_mutex_unlock(&q->lock);
}

/// Discard queued bytes, clear the closed flag and bump the generation so
/// any producer still parked on the old generation wakes and returns -1.
/// Counters are kept (diagnostics survive a reboot of the queue).
static inline void ish_tty_output_queue_reset(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return;
    pthread_mutex_lock(&q->lock);
    q->head = 0;
    q->count = 0;
    q->closed = false;
    q->generation += 1;
    pthread_cond_broadcast(&q->space);
    pthread_mutex_unlock(&q->lock);
}

/// Wake blocked producers so they re-check (they return -1 once: EINTR).
/// The queue stays open and queued bytes stay intact. Used when the output
/// callback owner changes: a producer parked on a full queue must never stay
/// blocked across a terminal teardown / replacement.
static inline void ish_tty_output_queue_interrupt(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return;
    pthread_mutex_lock(&q->lock);
    q->generation += 1;
    pthread_cond_broadcast(&q->space);
    pthread_mutex_unlock(&q->lock);
}

/// Destroy the queue. Callers must have woken/released every producer first
/// (`cancel` + join, or no producers): destroying while a thread is inside
/// `push` is undefined behaviour.
static inline void ish_tty_output_queue_destroy(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return;
    pthread_mutex_lock(&q->lock);
    q->closed = true;
    q->generation += 1;
    pthread_cond_broadcast(&q->space);
    pthread_mutex_unlock(&q->lock);
    pthread_cond_destroy(&q->space);
    pthread_mutex_destroy(&q->lock);
    free(q->ring);
    q->ring = NULL;
    q->initialised = false;
}

static inline void ish_tty_output_queue_drop_oldest_locked(ish_tty_output_queue_t *q, size_t n) {
    if (n > q->count) n = q->count;
    q->head = (q->head + n) % q->capacity;
    q->count -= n;
    q->droppedBytes += n;
}

/// Enqueue `len` bytes.
///
/// `mayBlock == true` is for guest writer threads: while the queue is at or
/// above the high watermark (and not closed/interrupted) the caller sleeps on
/// the condition variable. `mayBlock == false` never waits: the oldest queued
/// bytes are dropped to make room.
///
/// Returns the number of bytes accepted (== len, except that a single write
/// larger than `capacity` keeps only its newest `capacity` bytes and counts
/// the rest as dropped), or -1 when the queue is closed / this waiter was
/// interrupted / arguments are invalid.
static inline ssize_t ish_tty_output_queue_push(ish_tty_output_queue_t *q,
                                                const void *buf,
                                                size_t len,
                                                bool mayBlock) {
    if (q == NULL || !q->initialised || buf == NULL) return -1;
    if (len == 0) return 0;
    pthread_mutex_lock(&q->lock);
    const uint64_t startGeneration = q->generation;
    if (mayBlock) {
        while (!q->closed && q->generation == startGeneration && q->count >= q->highWatermark) {
            pthread_cond_wait(&q->space, &q->lock);
        }
    }
    if (q->closed || q->generation != startGeneration) {
        pthread_mutex_unlock(&q->lock);
        return -1;
    }
    const uint8_t *bytes = (const uint8_t *)buf;
    size_t accepted = len;
    if (accepted > q->capacity) {
        const size_t drop = accepted - q->capacity;
        q->droppedBytes += drop;
        bytes += drop;
        accepted = q->capacity;
    }
    if (q->count + accepted > q->capacity) {
        ish_tty_output_queue_drop_oldest_locked(q, q->count + accepted - q->capacity);
    }
    const size_t tail = (q->head + q->count) % q->capacity;
    size_t first = q->capacity - tail;
    if (first > accepted) first = accepted;
    memcpy(q->ring + tail, bytes, first);
    if (accepted > first) memcpy(q->ring, bytes + first, accepted - first);
    q->count += accepted;
    q->enqueuedBytes += accepted;
    pthread_mutex_unlock(&q->lock);
    return (ssize_t)accepted;
}

/// Consumer side: copy up to `max` bytes out in FIFO order. Never blocks
/// beyond the short mutex hold. Broadcasts `space` when the fill level drops
/// below the high watermark, waking blocked producers.
static inline size_t ish_tty_output_queue_pop(ish_tty_output_queue_t *q, void *dst, size_t max) {
    if (q == NULL || !q->initialised || dst == NULL || max == 0) return 0;
    pthread_mutex_lock(&q->lock);
    size_t n = q->count < max ? q->count : max;
    if (n > 0) {
        size_t first = q->capacity - q->head;
        if (first > n) first = n;
        memcpy(dst, q->ring + q->head, first);
        if (n > first) memcpy((uint8_t *)dst + first, q->ring, n - first);
        q->head = (q->head + n) % q->capacity;
        q->count -= n;
        q->consumedBytes += n;
        if (q->count < q->highWatermark) pthread_cond_broadcast(&q->space);
    }
    pthread_mutex_unlock(&q->lock);
    return n;
}

/// Number of trailing bytes in [bytes, bytes+n) that form an INCOMPLETE
/// UTF-8 sequence (a lead byte whose continuation bytes are not all present).
/// Returns 0 for valid text, complete sequences and clearly invalid bytes.
static inline size_t ish_tty_utf8_incomplete_tail(const uint8_t *bytes, size_t n) {
    if (bytes == NULL || n == 0) return 0;
    size_t i = n;
    size_t inspected = 0;
    while (i > 0 && inspected < 4) {
        i -= 1;
        inspected += 1;
        const uint8_t b = bytes[i];
        if ((b & 0xC0) == 0x80) continue; // continuation byte: keep scanning back
        size_t need;
        if ((b & 0x80) == 0) need = 1;
        else if ((b & 0xE0) == 0xC0) need = 2;
        else if ((b & 0xF0) == 0xE0) need = 3;
        else if ((b & 0xF8) == 0xF0) need = 4;
        else need = 1; // invalid lead byte: treat as data
        const size_t have = n - i;
        return have < need ? have : 0;
    }
    return 0;
}

/// `pop` for the text path: when the pop filled `max` and more bytes remain
/// queued, an incomplete trailing UTF-8 sequence is left in the queue for the
/// next pop instead of being split. If the queue has no more bytes, the
/// (possibly incomplete) tail is returned as-is so a stream that ends mid
/// sequence cannot stall the consumer forever.
static inline size_t ish_tty_output_queue_pop_utf8(ish_tty_output_queue_t *q, void *dst, size_t max) {
    size_t n = ish_tty_output_queue_pop(q, dst, max);
    if (n == 0 || n < max) return n;
    const size_t tail = ish_tty_utf8_incomplete_tail((const uint8_t *)dst, n);
    if (tail == 0 || tail >= n) return n;
    pthread_mutex_lock(&q->lock);
    if (q->count > 0) {
        // Rewind the read head over the trailing bytes. They are still in the
        // ring right before the (already advanced) head, so nothing is copied.
        q->head = (q->head + q->capacity - tail) % q->capacity;
        q->count += tail;
        q->consumedBytes -= tail;
        n -= tail;
    }
    pthread_mutex_unlock(&q->lock);
    return n;
}

// MARK: - Diagnostics (safe from any thread)

static inline size_t ish_tty_output_queue_count(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return 0;
    pthread_mutex_lock(&q->lock);
    const size_t n = q->count;
    pthread_mutex_unlock(&q->lock);
    return n;
}

static inline uint64_t ish_tty_output_queue_dropped(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return 0;
    pthread_mutex_lock(&q->lock);
    const uint64_t n = q->droppedBytes;
    pthread_mutex_unlock(&q->lock);
    return n;
}

static inline uint64_t ish_tty_output_queue_enqueued(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return 0;
    pthread_mutex_lock(&q->lock);
    const uint64_t n = q->enqueuedBytes;
    pthread_mutex_unlock(&q->lock);
    return n;
}

static inline uint64_t ish_tty_output_queue_consumed(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return 0;
    pthread_mutex_lock(&q->lock);
    const uint64_t n = q->consumedBytes;
    pthread_mutex_unlock(&q->lock);
    return n;
}

static inline bool ish_tty_output_queue_is_closed(ish_tty_output_queue_t *q) {
    if (q == NULL || !q->initialised) return true;
    pthread_mutex_lock(&q->lock);
    const bool closed = q->closed;
    pthread_mutex_unlock(&q->lock);
    return closed;
}

#ifdef __cplusplus
}
#endif

#endif /* ISH_TTY_OUTPUT_QUEUE_H */
