// [R19.6 E4] Executable harness for the SHIPPING bounded TTY output queue
// (`src/ios/iSH/ISHTTYOutputQueue.h`, included verbatim).
//
// Not an iOS build and not a device test: it compiles the header-only queue
// with the host C compiler and exercises the producer/consumer contract that
// `ish_tty_write` relies on:
//   * FIFO byte order across ring wrap,
//   * bounded capacity with drop-oldest + drop accounting,
//   * blocking producer waits at the high watermark and is woken by pop,
//   * interrupt wakes a blocked producer (returns -1) without closing,
//   * cancel closes + wakes; reopen accepts; reset discards,
//   * UTF-8-safe pop never splits a multi-byte sequence while more is queued,
//   * a non-blocking (main-thread) push never waits even when full.
//
// Build/run (macOS or Linux):
//   cc -std=c11 -pthread -Wall -Wextra -Werror -O1 \
//      src/ios/MinisTests/Standalone/R196TTYOutputQueueTests.c -o /tmp/r196-ttyq && /tmp/r196-ttyq

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "../../iSH/ISHTTYOutputQueue.h"

static int failures = 0;
static void check(const char *label, int condition) {
    printf(condition ? "PASS %s\n" : "FAIL %s\n", label);
    if (!condition) failures++;
}
static void sleep_ms(int ms) { usleep((useconds_t)ms * 1000u); }

typedef struct {
    ish_tty_output_queue_t *q;
    const uint8_t *data;
    size_t len;
    bool mayBlock;
    ssize_t result;
    atomic_bool done;
} ProducerJob;

static void *producer_thread(void *raw) {
    ProducerJob *job = (ProducerJob *)raw;
    job->result = ish_tty_output_queue_push(job->q, job->data, job->len, job->mayBlock);
    atomic_store(&job->done, true);
    return NULL;
}

static void fill_bytes(uint8_t *out, size_t n, uint8_t start) {
    for (size_t i = 0; i < n; i++) out[i] = (uint8_t)(start + i);
}

int main(void) {
    // 1. FIFO across ring wrap + counters.
    {
        ish_tty_output_queue_t q;
        check("init succeeds", ish_tty_output_queue_init(&q, 16, 8));
        uint8_t a[10], b[10], out[32];
        fill_bytes(a, 10, 0);
        fill_bytes(b, 10, 10);
        check("first push accepted in full", ish_tty_output_queue_push(&q, a, 10, false) == 10);
        check("no drop below capacity", ish_tty_output_queue_dropped(&q) == 0 && ish_tty_output_queue_count(&q) == 10);
        check("second push accepted", ish_tty_output_queue_push(&q, b, 10, false) == 10);
        check("ring bounded to capacity", ish_tty_output_queue_count(&q) == 16);
        check("oldest 4 bytes dropped and counted", ish_tty_output_queue_dropped(&q) == 4);
        check("pop returns capacity bytes", ish_tty_output_queue_pop(&q, out, sizeof(out)) == 16);
        check("pop preserves FIFO order after drop", out[0] == 4 && out[11] == 15 && out[15] == 19);
        check("drain leaves queue empty", ish_tty_output_queue_count(&q) == 0);
        check("counters: enqueued/consumed", ish_tty_output_queue_enqueued(&q) == 20 && ish_tty_output_queue_consumed(&q) == 16);
        check("pop on empty returns 0", ish_tty_output_queue_pop(&q, out, 4) == 0);
        ish_tty_output_queue_destroy(&q);
    }

    // 2. A single write larger than capacity keeps only the newest tail.
    {
        ish_tty_output_queue_t q;
        check("init 8/8", ish_tty_output_queue_init(&q, 8, 8));
        uint8_t in[12], out[16];
        fill_bytes(in, 12, 0);
        check("oversized push accepted", ish_tty_output_queue_push(&q, in, 12, false) == 8);
        check("oversized push counts dropped prefix", ish_tty_output_queue_dropped(&q) == 4);
        check("oversized push keeps newest capacity bytes", ish_tty_output_queue_pop(&q, out, sizeof(out)) == 8
              && out[0] == 4 && out[7] == 11);
        ish_tty_output_queue_destroy(&q);
    }

    // 3. Blocking producer waits at the high watermark and is woken by pop.
    {
        ish_tty_output_queue_t q;
        check("init 16/8 for blocking test", ish_tty_output_queue_init(&q, 16, 8));
        uint8_t fill[8], more[4], out[16];
        fill_bytes(fill, 8, 100);
        fill_bytes(more, 4, 200);
        check("fill to high watermark", ish_tty_output_queue_push(&q, fill, 8, false) == 8);
        ProducerJob job = { .q = &q, .data = more, .len = 4, .mayBlock = true, .result = -99, .done = false };
        pthread_t thread;
        check("producer thread started", pthread_create(&thread, NULL, producer_thread, &job) == 0);
        sleep_ms(80);
        check("blocking producer is parked while at/above high watermark", !atomic_load(&job.done));
        check("queue still holds exactly the watermark", ish_tty_output_queue_count(&q) == 8);
        check("pop frees space", ish_tty_output_queue_pop(&q, out, 8) == 8);
        pthread_join(thread, NULL);
        check("blocking producer woke after pop", atomic_load(&job.done) && job.result == 4);
        check("woken producer's bytes are queued in order", ish_tty_output_queue_pop(&q, out, 16) == 4
              && out[0] == 200 && out[3] == 203);
        check("no drops on the blocking path", ish_tty_output_queue_dropped(&q) == 0);
        ish_tty_output_queue_destroy(&q);
    }

    // 4. interrupt() wakes a parked producer with -1 but leaves the queue open.
    {
        ish_tty_output_queue_t q;
        check("init 16/8 for interrupt test", ish_tty_output_queue_init(&q, 16, 8));
        uint8_t fill[8], more[4], out[24];
        fill_bytes(fill, 8, 1);
        fill_bytes(more, 4, 50);
        ish_tty_output_queue_push(&q, fill, 8, false);
        ProducerJob job = { .q = &q, .data = more, .len = 4, .mayBlock = true, .result = -99, .done = false };
        pthread_t thread;
        pthread_create(&thread, NULL, producer_thread, &job);
        sleep_ms(80);
        check("producer parked before interrupt", !atomic_load(&job.done));
        ish_tty_output_queue_interrupt(&q);
        pthread_join(thread, NULL);
        check("interrupt wakes producer with -1", atomic_load(&job.done) && job.result == -1);
        check("interrupt does not close the queue", !ish_tty_output_queue_is_closed(&q));
        uint8_t extra[2] = { 77, 78 };
        check("queue still accepts pushes after interrupt", ish_tty_output_queue_push(&q, extra, 2, false) == 2);
        check("queued bytes survive interrupt", ish_tty_output_queue_pop(&q, out, sizeof(out)) == 10
              && out[0] == 1 && out[7] == 8 && out[8] == 77 && out[9] == 78);
        // A producer arriving after the interrupt uses the new generation and
        // blocks normally until the consumer drains.
        ProducerJob second = { .q = &q, .data = more, .len = 4, .mayBlock = true, .result = -99, .done = false };
        ish_tty_output_queue_push(&q, fill, 8, false);
        pthread_t t2;
        pthread_create(&t2, NULL, producer_thread, &second);
        sleep_ms(80);
        check("post-interrupt producer parks on the new generation", !atomic_load(&second.done));
        check("pop wakes the new producer", ish_tty_output_queue_pop(&q, out, 8) == 8);
        pthread_join(t2, NULL);
        check("post-interrupt producer completes", atomic_load(&second.done) && second.result == 4);
        ish_tty_output_queue_destroy(&q);
    }

    // 5. cancel() closes + wakes; reopen accepts; reset discards.
    {
        ish_tty_output_queue_t q;
        check("init 16/8 for cancel test", ish_tty_output_queue_init(&q, 16, 8));
        uint8_t fill[8], more[4], out[16];
        fill_bytes(fill, 8, 10);
        fill_bytes(more, 4, 20);
        ish_tty_output_queue_push(&q, fill, 8, false);
        ProducerJob job = { .q = &q, .data = more, .len = 4, .mayBlock = true, .result = -99, .done = false };
        pthread_t thread;
        pthread_create(&thread, NULL, producer_thread, &job);
        sleep_ms(80);
        check("producer parked before cancel", !atomic_load(&job.done));
        ish_tty_output_queue_cancel(&q);
        pthread_join(thread, NULL);
        check("cancel wakes producer with -1", atomic_load(&job.done) && job.result == -1);
        check("cancelled queue reports closed", ish_tty_output_queue_is_closed(&q));
        check("cancelled queue rejects new pushes", ish_tty_output_queue_push(&q, more, 4, false) == -1);
        check("queued bytes remain readable after cancel", ish_tty_output_queue_pop(&q, out, sizeof(out)) == 8);
        ish_tty_output_queue_reopen(&q);
        check("reopen accepts pushes again", ish_tty_output_queue_push(&q, more, 4, false) == 4);
        check("reset discards queued bytes and stays open", (ish_tty_output_queue_reset(&q), ish_tty_output_queue_count(&q) == 0 && !ish_tty_output_queue_is_closed(&q)));
        check("push works after reset", ish_tty_output_queue_push(&q, fill, 3, false) == 3
              && ish_tty_output_queue_pop(&q, out, 4) == 3 && out[0] == 10);
        ish_tty_output_queue_destroy(&q);
    }

    // 6. UTF-8-safe pop does not split a multi-byte sequence across chunks.
    {
        ish_tty_output_queue_t q;
        check("init 32/32 for UTF-8 test", ish_tty_output_queue_init(&q, 32, 32));
        const uint8_t emoji[4] = { 0xF0, 0x9F, 0x8C, 0x8A }; // 🌊
        uint8_t in[10];
        memcpy(in, "abc", 3);
        memcpy(in + 3, emoji, 4);
        memcpy(in + 7, "xyz", 3);
        check("UTF-8 input queued", ish_tty_output_queue_push(&q, in, sizeof(in), false) == 10);
        uint8_t first[5], second[5], third[5];
        size_t n1 = ish_tty_output_queue_pop_utf8(&q, first, 5);
        check("incomplete trailing sequence is left for the next pop", n1 == 3 && memcmp(first, "abc", 3) == 0);
        size_t n2 = ish_tty_output_queue_pop_utf8(&q, second, 5);
        check("emoji arrives whole in the next chunk", n2 == 5 && memcmp(second, emoji, 4) == 0 && second[4] == 'x');
        size_t n3 = ish_tty_output_queue_pop_utf8(&q, third, 5);
        check("remaining ASCII drains", n3 == 2 && memcmp(third, "yz", 2) == 0);
        check("all bytes delivered exactly once", ish_tty_output_queue_count(&q) == 0
              && ish_tty_output_queue_consumed(&q) == 10 && ish_tty_output_queue_dropped(&q) == 0);
        // A stream that ENDS with an incomplete sequence must not stall.
        uint8_t partial[2] = { 0xE2, 0x82 };
        ish_tty_output_queue_push(&q, partial, 2, false);
        uint8_t tail[4];
        check("incomplete final tail is delivered when queue drains", ish_tty_output_queue_pop_utf8(&q, tail, 4) == 2
              && tail[0] == 0xE2 && tail[1] == 0x82);
        check("valid complete input has no incomplete tail", ish_tty_utf8_incomplete_tail(in, sizeof(in)) == 0);
        ish_tty_output_queue_destroy(&q);
    }

    // 7. Non-blocking (main-thread) push never waits even when full.
    {
        ish_tty_output_queue_t q;
        check("init 8/4 for non-blocking test", ish_tty_output_queue_init(&q, 8, 4));
        uint8_t a[8], b[8], out[16];
        fill_bytes(a, 8, 1);
        fill_bytes(b, 8, 9);
        ish_tty_output_queue_push(&q, a, 8, false);
        check("full queue accepts non-blocking push immediately", ish_tty_output_queue_push(&q, b, 8, false) == 8);
        check("drop-oldest keeps the newest bytes", ish_tty_output_queue_dropped(&q) == 8
              && ish_tty_output_queue_pop(&q, out, 16) == 8 && out[0] == 9 && out[7] == 16);
        ish_tty_output_queue_destroy(&q);
    }

    // 8. Invalid arguments are rejected without touching memory.
    {
        check("init(NULL) fails", !ish_tty_output_queue_init(NULL, 8, 4));
        ish_tty_output_queue_t zeroCapacity;
        check("init(capacity 0) fails", !ish_tty_output_queue_init(&zeroCapacity, 0, 4));
        ish_tty_output_queue_t q;
        check("init 8/0 clamps watermark", ish_tty_output_queue_init(&q, 8, 0) && q.highWatermark == 1);
        check("push(NULL buf) rejected", ish_tty_output_queue_push(&q, NULL, 4, false) == -1);
        check("push(len 0) is a no-op", ish_tty_output_queue_push(&q, "x", 0, true) == 0);
        uint8_t out[4];
        check("pop(max 0) returns 0", ish_tty_output_queue_pop(&q, out, 0) == 0);
        ish_tty_output_queue_destroy(&q);
    }

    printf(failures == 0 ? "R196_TTY_QUEUE_OK\n" : "R196_TTY_QUEUE_FAILURES=%d\n", failures);
    return failures == 0 ? 0 : 1;
}
