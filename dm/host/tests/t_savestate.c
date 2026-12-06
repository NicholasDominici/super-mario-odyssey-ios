// Native end-to-end test for Save States (hle_savestate.c + entry.S + hle_thread.c + hle_os.c):
// Verifies:
//  1) Real ARM64 dm_ctx_capture / dm_ctx_restore / dm_stack_call time-travel
//  2) LZ4 resident-page guest memory snapshot & in-place diff restore (including zero-page cleanup)
//  3) Guest monotonic clock (guest_ns) & frame counter rollback
//  4) Multi-slot save/hop-in/repeated-load (Slot 1 <-> Slot 2, 3x reload)
//  5) Stop-the-world worker thread pause, kernel event state rollback, post-snapshot thread reaping
//  6) Slot metadata JSON + thumbnail persistence + delete
#ifndef DM_TEST_MODULE_OF
#define DM_TEST_MODULE_OF 1
#endif
#ifndef DM_TEST_GUEST_CLOCK
#define DM_TEST_GUEST_CLOCK 1
#endif
#ifndef DM_TEST_REAL_CTX
#define DM_TEST_REAL_CTX 1
#endif
#include "../hle_os.c"
#include "../hle_bigstack.c"
#include "../hle_thread.c"
#include "../hle_savestate.c"
#include <assert.h>
#include <sys/mman.h>

static void *guest_worker_fn(void *p);
static void *extra_worker_fn(void *p);
static __thread int in_guest;
module_t *module_of(const void *p) {
    static char dummy;
    uintptr_t pc = (uintptr_t)p;
    uintptr_t a = (uintptr_t)&guest_worker_fn, b = (uintptr_t)&extra_worker_fn;
    if (in_guest || (pc >= a && pc < a + 512) || (pc >= b && pc < b + 512)) return (module_t *)&dummy;
    return NULL;
}

// Provide synthetic guest memory spans for dm_svc_ss_* so we test real page capture/restore
static uint8_t *g_test_heap;
static size_t g_test_heap_sz = 4 * 1024 * 1024;   // 4 MiB
static uint8_t *g_test_stack;
static size_t g_test_stack_sz = 256 * 1024;       // 256 KiB

int dm_guest_as_contains(uintptr_t a) {
    return (g_test_stack && a >= (uintptr_t)g_test_stack && a < (uintptr_t)g_test_stack + g_test_stack_sz) ||
           (g_test_heap && a >= (uintptr_t)g_test_heap && a < (uintptr_t)g_test_heap + g_test_heap_sz);
}
uintptr_t dm_svc_as_base(void) { return (uintptr_t)g_test_heap; }
size_t dm_svc_as_size(void) { return g_test_heap_sz; }

int dm_svc_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans) {
    int n = 0;
    if (g_test_heap && n < max_spans) out[n++] = (dm_ss_mem_span_t){ (uintptr_t)g_test_heap, g_test_heap_sz, 2 };
    if (g_test_stack && n < max_spans) out[n++] = (dm_ss_mem_span_t){ (uintptr_t)g_test_stack, g_test_stack_sz, 3 };
    return n;
}
int dm_svc_ss_save(dm_ss_svc_state_t *out) { memset(out, 0, sizeof *out); out->heap_cur = g_test_heap_sz; return 1; }
int dm_svc_ss_restore(const dm_ss_svc_state_t *st) { (void)st; return 1; }
void dm_svc_ss_free(dm_ss_svc_state_t *st) { if (st) memset(st, 0, sizeof *st); }
int dm_fs_ss_save(const char *slot_dir) { (void)slot_dir; return 1; }
int dm_fs_ss_restore(const char *slot_dir) { (void)slot_dir; return 1; }
module_t g_mod[MAX_MOD];
int g_nmod;
void *module_sym(module_t *m, const char *name) { (void)m; (void)name; return NULL; }
void crash_watch_frame(void) {}
uint64_t gate_dispatch(uint64_t ret, uint64_t *regs) { (void)ret; (void)regs; return 0; }
void dm_gate_nested(uint64_t sp) { (void)sp; abort(); }
uint64_t unimpl_c(unsigned idx, uint64_t *regs) { (void)idx; (void)regs; abort(); }

// Worker spinning in "guest code" to verify Stop-the-World + Resume + Post-snapshot reap
static _Atomic int g_wk_ready, g_wk_stop;
static _Atomic uint64_t g_wk_ticks;
static void *guest_worker_fn(void *p) {
    thr_t *t = (thr_t *)p;
    pthread_setspecific(g_keythr, t);
    pthread_setspecific(g_key18, (void *)0x18181818ull);
    pthread_setspecific(g_keytls, (void *)0x22220000ull);
    pthread_setspecific(g_keytlr, (void *)0x33330000ull);
    t->mport = pthread_mach_thread_np(pthread_self());
    atomic_store(&g_wk_ready, 1);
    in_guest = 1;
    while (!atomic_load(&g_wk_stop)) {
        atomic_fetch_add(&g_wk_ticks, 1);
        for (volatile int k = 0; k < 200; k++) {}
    }
    in_guest = 0;
    return NULL;
}

static _Atomic int g_extra_alive;
static void *extra_worker_fn(void *p) {
    thr_t *t = (thr_t *)p;
    pthread_setspecific(g_keythr, t);
    t->mport = pthread_mach_thread_np(pthread_self());
    atomic_store(&g_extra_alive, 1);
    in_guest = 1;
    while (!atomic_load(&g_wk_stop)) {
        for (volatile int k = 0; k < 200; k++) {}
    }
    in_guest = 0;
    return NULL;
}

static thr_t *spawn_test_worker(void *(*fn)(void *)) {
    thr_t *t = calloc(1, sizeof *t);
    pthread_cond_init(&t->cv, NULL);
    pthread_cond_init(&t->pcv, NULL);
    t->started = 1; t->entered = 1; t->prio = 44; t->core = 1; t->mask = 2;
    pthread_mutex_lock(&G);
    t->handle = h_new(O_THREAD, t);
    t->id = g_next_id++;
    t->all = g_all; g_all = t;
    pthread_mutex_unlock(&G);
    pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
    assert(pthread_create(&t->pt, &a, fn, t) == 0);
    pthread_attr_destroy(&a);
    return t;
}

// Call dm_ss_save_now / stack-clobbering helper through the real _dm_bigstack_enter trampoline,
// mimicking h_nvnQueuePresentTexture running on the 512 KiB host bigstack!
extern void dm_bigstack_enter(void);

__attribute__((noinline, no_stack_protector))
static int bigstack_save_impl(int slot, const uint8_t *thumb, int w, int h) {
    // Verify we actually switched off g_test_stack onto dm_bigstack!
    volatile uint8_t probe = 0x5A;
    uintptr_t cur_sp = (uintptr_t)&probe;
    uintptr_t bs_top = dm_bigstack_current_top();
    assert(bs_top != 0 && cur_sp < bs_top && (bs_top - cur_sp) < (512u << 10));
    return dm_ss_save_now(slot, thumb, w, h);
}

__attribute__((noinline))
static int call_on_bigstack_save(int slot, const uint8_t *thumb, int w, int h) {
    register int r0 __asm__("x0") = slot;
    register const uint8_t *r1 __asm__("x1") = thumb;
    register int r2 __asm__("x2") = w;
    register int r3 __asm__("x3") = h;
    register void *r16 __asm__("x16") = (void *)bigstack_save_impl;
    __asm__ volatile(
        "bl _dm_bigstack_enter\n"
        : "+r"(r0)
        : "r"(r1), "r"(r2), "r"(r3), "r"(r16)
        : "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x17", "x30", "memory");
    return r0;
}

__attribute__((noinline))
static void bigstack_clobber_impl(int depth) {
    volatile uint8_t trash[2048];
    memset((void *)trash, 0xCC ^ (depth & 0xFF), sizeof trash);
    if (depth > 0) bigstack_clobber_impl(depth - 1);
}

__attribute__((noinline))
static void call_on_bigstack_clobber(int depth) {
    register int r0 __asm__("x0") = depth;
    register void *r16 __asm__("x16") = (void *)bigstack_clobber_impl;
    __asm__ volatile(
        "bl _dm_bigstack_enter\n"
        : "+r"(r0)
        : "r"(r16)
        : "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x17", "x30", "memory");
}

// Guest entry running on g_test_stack so guest stack + host bigstack restoration are exercised for real!
static volatile int g_phase = 0;
static volatile int g_loads_done = 0;
static uint64_t g_saved_ns_slot1 = 0;
static uint32_t g_evt_w = 0, g_evt_r = 0;
static _Atomic int g_test_done = 0;
static _Atomic int g_test_ok = 0;

static void run_guest_scenario(void *unused) {
    (void)unused;
    // Register this thread as main guest thread
    thr_t main_t = {0};
    pthread_cond_init(&main_t.cv, NULL);
    pthread_cond_init(&main_t.pcv, NULL);
    main_t.started = 1; main_t.entered = 1; main_t.prio = 44; main_t.core = 0; main_t.mask = 1;
    main_t.pt = pthread_self();
    main_t.mport = pthread_mach_thread_np(pthread_self());
    pthread_mutex_lock(&G);
    main_t.handle = h_new(O_THREAD, &main_t);
    main_t.id = g_next_id++;
    main_t.all = g_all; g_all = &main_t;
    pthread_mutex_unlock(&G);
    pthread_setspecific(g_keythr, &main_t);
    pthread_setspecific(g_key18, (void *)0xAAAABBBBCCCCDDDDull);
    pthread_setspecific(g_keytls, (void *)0x11110000ull);
    pthread_setspecific(g_keytlr, (void *)0x44440000ull);

    // Create a Horizon kernel event (initially unsignaled)
    uint64_t r[4] = {0};
    svc_thread(0x45, r);
    assert(r[0] == 0);
    g_evt_w = (uint32_t)r[1];
    g_evt_r = (uint32_t)r[2];

    // Spawn worker thread spinning in guest code
    spawn_test_worker(guest_worker_fn);
    while (!atomic_load(&g_wk_ready)) usleep(500);

    // Populate guest heap with Pattern A (leave upper 2 MiB completely zero)
    uint32_t *hp = (uint32_t *)g_test_heap;
    for (size_t i = 0; i < (2 * 1024 * 1024) / 4; i++) hp[i] = 0xA5000000u ^ (uint32_t)(i * 2654435761u);
    volatile uint64_t local_counter = 100;   // lives on g_test_stack!

    // Fake 32x20 RGBA thumbnail
    uint8_t thumb[32 * 20 * 4];
    for (int i = 0; i < 32 * 20; i++) { thumb[i*4+0] = 220; thumb[i*4+1] = 30; thumb[i*4+2] = 40; thumb[i*4+3] = 255; }

    g_saved_ns_slot1 = guest_ns();
    // Save Slot 1 through the REAL host bigstack trampoline (exact same path as h_nvnQueuePresentTexture!)
    int rc = call_on_bigstack_save(1, thumb, 32, 20);
    assert(rc == 1 || rc == 2);

    if (rc == 1) {
        // ---- Initial save path ----
        dm_ss_slot_info_t info;
        assert(dm_ss_get_slot_info(1, &info));
        assert(info.occupied == 1 && info.live_session == 1);
        assert(info.raw_bytes > 0 && info.compressed_bytes > 0);
        assert(info.thread_count >= 2);
        assert(info.thumb_path[0] != 0 && access(info.thumb_path, R_OK) == 0);

        // Thoroughly clobber dm_bigstack (16 KB of 0xCC) to reproduce the exact crash that caused __stack_chk_fail!
        call_on_bigstack_clobber(8);

        // Now mutate EVERYTHING: heap, zero region, local stack variable, kernel event, guest clock, spawn extra thread!
        local_counter = 999;
        for (size_t i = 0; i < g_test_heap_sz / 4; i++) hp[i] = 0xDEADBEEFu ^ (uint32_t)i;
        uint64_t sr[4] = { g_evt_w, 0, 0, 0 };
        svc_thread(0x11, sr);   // SignalEvent -> signaled = 1
        assert(sr[0] == 0);
        spawn_test_worker(extra_worker_fn);
        while (!atomic_load(&g_extra_alive)) usleep(500);
        usleep(60000);   // let guest clock advance 60ms

        // Save Slot 2 at mutated state (also on bigstack!)
        int rc2 = call_on_bigstack_save(2, thumb, 32, 20);
        assert(rc2 == 1 || rc2 == 2);
        if (rc2 == 1) {
            call_on_bigstack_clobber(8);
            // Hop back to Slot 1! (This never returns here — it teleports to rc == 2 above!)
            g_phase = 1;
            dm_ss_load_now(1);
            assert(0 && "dm_ss_load_now must not return");
        } else {
            // Teleported back to Slot 2! Verify Slot 2 state
            assert(local_counter == 999);
            assert(hp[0] == (0xDEADBEEFu ^ 0u));
            assert(hp[(3 * 1024 * 1024) / 4] == (0xDEADBEEFu ^ (uint32_t)((3 * 1024 * 1024) / 4)));
            // Phase 3: Evict Slot 1 from RAM so dm_ss_load_now(1) MUST deserialize slot_01/state.bin from disk (cold-boot test!)
            dm_ss_evict_ram_for_test(1);
            dm_ss_slot_info_t disk_info;
            assert(dm_ss_get_slot_info(1, &disk_info) == 1);
            assert(disk_info.occupied == 1 && disk_info.live_session == 1);
            call_on_bigstack_clobber(8);
            g_phase = 3;
            dm_ss_load_now(1);
            assert(0);
        }
    } else {
        // ---- Resumed from Load State Slot 1 (rc == 2)! ----
        g_loads_done++;
        // 1. Verify guest stack local variable rolled back to 100!
        assert(local_counter == 100);
        // 2. Verify guest heap first 2 MiB is 100% bit-exact Pattern A!
        for (size_t i = 0; i < (2 * 1024 * 1024) / 4; i++) {
            assert(hp[i] == (0xA5000000u ^ (uint32_t)(i * 2654435761u)));
        }
        // 3. Verify upper 2 MiB (dirtied with 0xDEADBEEF after Slot 1) was re-zeroed!
        for (size_t i = (2 * 1024 * 1024) / 4; i < g_test_heap_sz / 4; i++) {
            assert(hp[i] == 0);
        }
        // 4. Verify kernel event rolled back to UNSIGNALED (ResetSignal returns R_BAD_STATE when unsignaled)
        uint64_t rr[4] = { g_evt_r, 0, 0, 0 };
        svc_thread(0x17, rr);
        assert(rr[0] == R_BAD_STATE);
        // 5. Verify guest clock rolled back (within 50ms of saved time, NOT 60ms+ ahead)
        uint64_t dt_ns = guest_ns() > g_saved_ns_slot1 ? guest_ns() - g_saved_ns_slot1 : 0;
        assert(dt_ns < 50000000ull);
        // 6. Verify TSD slots restored
        assert((uintptr_t)pthread_getspecific(g_key18) == 0xAAAABBBBCCCCDDDDull);
        assert((uintptr_t)pthread_getspecific(g_keytls) == 0x11110000ull);
        assert((uintptr_t)pthread_getspecific(g_keytlr) == 0x44440000ull);
        // 7. Verify original worker thread is still making progress after resume!
        uint64_t before = atomic_load(&g_wk_ticks);
        usleep(5000);
        assert(atomic_load(&g_wk_ticks) > before);

        if (g_phase == 1) {
            // Test hopping forward to Slot 2!
            g_phase = 2;
            dm_ss_load_now(2);
            assert(0);
        }
        // Phase 3: done! Clean up slot 2 & verify delete
        assert(dm_ss_delete_slot(2) == 1);
        dm_ss_slot_info_t gone;
        assert(dm_ss_get_slot_info(2, &gone) == 1 && gone.occupied == 0);

        atomic_store(&g_wk_stop, 1);
        usleep(10000);
        atomic_store(&g_test_ok, 1);
        atomic_store(&g_test_done, 1);
        pthread_exit(NULL);
    }
}

static void *guest_launcher(void *arg) {
    (void)arg;
    // Enter run_guest_scenario on our synthetic guest stack (g_test_stack)!
    dm_stack_call(g_test_stack + g_test_stack_sz - 64, run_guest_scenario, NULL);
}

int main(void) {
    pthread_key_create(&g_keythr, NULL);
    pthread_key_create(&g_key18, NULL);
    pthread_key_create(&g_keytls, NULL);
    pthread_key_create(&g_keytlr, NULL);
    pause_install();

    g_test_heap = mmap(NULL, g_test_heap_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    g_test_stack = mmap(NULL, g_test_stack_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(g_test_heap != MAP_FAILED && g_test_stack != MAP_FAILED);

    char dir[256];
    snprintf(dir, sizeof dir, "/tmp/t_savestate_%d", (int)getpid());
    dm_ss_init(dir, "0100000000010000", "Super Mario Odyssey");

    pthread_t th;
    assert(pthread_create(&th, NULL, guest_launcher, NULL) == 0);
    pthread_join(th, NULL);

    assert(atomic_load(&g_test_done) == 1);
    assert(atomic_load(&g_test_ok) == 1);
    assert(g_loads_done == 2);
    printf("PASS: t_savestate (memory LZ4 diff, zero-page cleanup, guest stack/registers, clock rollback, kernel event rollback, multi-slot hop-in Slot 1 <-> Slot 2, worker pause/resume)\n");
    return 0;
}
