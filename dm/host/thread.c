// Guest thread environment: gate slot = host gate entry; x18 slot cleared; tpidr_el0 slot = ELF TLS block; tpidrro_el0 slot = Horizon ThreadLocalRegion (0x200).
// The SDK's internal critical section takes the current thread object pointer from TLR[0x1f8]; here each thread gets a zero-initialized object allocated and written in.
// All TLS/TLR blocks live in a fixed-address deterministic arena (0x7250000000 on iOS) so save states
// capture/restore every thread's TLS+TLR bit-for-bit at identical virtual addresses across cold boots.
#include "dm.h"
#include <mach/mach.h>
#include <sys/mman.h>

#define TLS_SIZE 8192
#define TLR_SIZE 0x200
#define THREAD_OBJ_SIZE 0x400
#define TLS_SLOT_STRIDE 0x4000u   // 16 KiB per slot: +0x0000 TLS (8 KiB), +0x2000 TLR + ThreadObj (0x600)
#define TLS_MAX_SLOTS 1024u       // 16 MiB total VA; slot 0 is reserved for I_UserExcAddr
#define TLS_ARENA_SIZE ((size_t)TLS_MAX_SLOTS * TLS_SLOT_STRIDE)

extern void dm_gate(void);        // entry.S: common gate entry
static pthread_key_t g_keyown;    // slot index (1-based) owned by this pthread, freed on exit
static pthread_once_t g_keyown_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t g_tls_mu = PTHREAD_MUTEX_INITIALIZER;
static uint8_t *g_tls_arena;
static uint8_t g_tls_used[TLS_MAX_SLOTS];
static uint32_t g_tls_hw = 1;     // slot 0 reserved for I_UserExcAddr

static void tls_arena_ensure_locked(void) {
    if (g_tls_arena) return;
    static const uintptr_t hints[] = { 0x7250000000ULL, 0x7350000000ULL, 0x162000000ULL };
    uint8_t *got = MAP_FAILED;
    for (size_t i = 0; i < sizeof(hints) / sizeof(hints[0]); i++) {
        vm_address_t req = (vm_address_t)hints[i];
        if (vm_allocate(mach_task_self(), &req, TLS_ARENA_SIZE, VM_FLAGS_FIXED) == KERN_SUCCESS) {
            got = (uint8_t *)req;
            break;
        }
    }
    if (got == MAP_FAILED) got = mmap(NULL, TLS_ARENA_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (got == MAP_FAILED) die("guest TLS arena mmap failed");
    g_tls_arena = got;
    g_tls_used[0] = 1;
    g_tls_hw = 1;
    LOG("guest TLS arena %p +%#zx", g_tls_arena, TLS_ARENA_SIZE);
}

static void own_free(void *p) {
    uintptr_t idx = (uintptr_t)p;
    if (!idx || idx >= TLS_MAX_SLOTS) return;
    pthread_mutex_lock(&g_tls_mu);
    g_tls_used[idx] = 0;
    pthread_mutex_unlock(&g_tls_mu);
}

static void own_key_init(void) {
    if (pthread_key_create(&g_keyown, own_free)) die("cannot create the free key for thread-local blocks");
}

void *dm_tls_user_exc_addr(void) {
    pthread_mutex_lock(&g_tls_mu);
    tls_arena_ensure_locked();
    void *p = g_tls_arena;
    pthread_mutex_unlock(&g_tls_mu);
    return p;
}

uintptr_t dm_tls_arena_base(void) {
    pthread_mutex_lock(&g_tls_mu);
    tls_arena_ensure_locked();
    uintptr_t b = (uintptr_t)g_tls_arena;
    pthread_mutex_unlock(&g_tls_mu);
    return b;
}

void dm_tls_arena_range(uintptr_t *base, size_t *committed_bytes) {
    pthread_mutex_lock(&g_tls_mu);
    if (g_tls_arena) {
        if (base) *base = (uintptr_t)g_tls_arena;
        if (committed_bytes) *committed_bytes = (size_t)g_tls_hw * TLS_SLOT_STRIDE;
    } else {
        if (base) *base = 0;
        if (committed_bytes) *committed_bytes = 0;
    }
    pthread_mutex_unlock(&g_tls_mu);
}

static uintptr_t tls_slot_for_addr_locked(uintptr_t addr) {
    if (!g_tls_arena || addr < (uintptr_t)g_tls_arena) return 0;
    uintptr_t off = addr - (uintptr_t)g_tls_arena;
    if (off >= TLS_ARENA_SIZE) return 0;
    uintptr_t idx = off / TLS_SLOT_STRIDE;
    return (idx >= 1 && idx < TLS_MAX_SLOTS) ? idx : 0;
}

void dm_tls_ss_reconcile(const uintptr_t *tls_addrs, const uintptr_t *tlr_addrs, int count) {
    pthread_mutex_lock(&g_tls_mu);
    tls_arena_ensure_locked();
    memset(g_tls_used + 1, 0, TLS_MAX_SLOTS - 1);
    uint32_t hw = 1;
    for (int i = 0; i < count; i++) {
        uintptr_t idx = tls_slot_for_addr_locked(tls_addrs ? tls_addrs[i] : 0);
        if (!idx) idx = tls_slot_for_addr_locked(tlr_addrs ? tlr_addrs[i] : 0);
        if (idx) {
            g_tls_used[idx] = 1;
            if ((uint32_t)(idx + 1) > hw) hw = (uint32_t)(idx + 1);
        }
    }
    if (hw > g_tls_hw) g_tls_hw = hw;
    pthread_mutex_unlock(&g_tls_mu);
}

void dm_tls_ss_adopt_current(uintptr_t tls_addr, uintptr_t tlr_addr) {
    pthread_once(&g_keyown_once, own_key_init);
    pthread_mutex_lock(&g_tls_mu);
    uintptr_t idx = tls_slot_for_addr_locked(tls_addr);
    if (!idx) idx = tls_slot_for_addr_locked(tlr_addr);
    if (idx) {
        g_tls_used[idx] = 1;
        if ((uint32_t)(idx + 1) > g_tls_hw) g_tls_hw = (uint32_t)(idx + 1);
    }
    pthread_mutex_unlock(&g_tls_mu);
    pthread_setspecific(g_keyown, (void *)idx);
}

void dm_tls_ss_disown_current(void) {
    pthread_once(&g_keyown_once, own_key_init);
    pthread_setspecific(g_keyown, NULL);
}

// Move a host-owned guest thread (e.g. audren render_main) off the fixed TLS arena onto private
// heap-allocated TLS/TLR copies so save-state memory restores never overwrite its live ThreadType*.
void dm_tls_detach_host_thread(void) {
    pthread_once(&g_keyown_once, own_key_init);
    void *old_tls = pthread_getspecific(g_keytls);
    void *old_tlr = pthread_getspecific(g_keytlr);
    uint8_t *new_tls = calloc(1, TLS_SIZE);
    uint8_t *new_tlr = calloc(1, TLR_SIZE + THREAD_OBJ_SIZE);
    if (!new_tls || !new_tlr) die("dm_tls_detach_host_thread alloc failed");
    if (old_tls) memcpy(new_tls, old_tls, TLS_SIZE);
    if (old_tlr) {
        memcpy(new_tlr, old_tlr, TLR_SIZE + THREAD_OBJ_SIZE);
        // If TLR[0x1f8] still points to the default inline ThreadObj inside old_tlr, rebase it;
        // if the SDK already wrote its own ThreadType*, preserve that live pointer verbatim!
        if (*(void **)(new_tlr + 0x1f8) == (uint8_t *)old_tlr + TLR_SIZE) {
            *(void **)(new_tlr + 0x1f8) = new_tlr + TLR_SIZE;
        }
    } else {
        *(void **)(new_tlr + 0x1f8) = new_tlr + TLR_SIZE;
    }
    uintptr_t prev = (uintptr_t)pthread_getspecific(g_keyown);
    if (prev >= 1 && prev < TLS_MAX_SLOTS) {
        pthread_mutex_lock(&g_tls_mu);
        g_tls_used[prev] = 0;
        pthread_mutex_unlock(&g_tls_mu);
    }
    pthread_setspecific(g_keyown, NULL);
    pthread_setspecific(g_keytls, new_tls);
    pthread_setspecific(g_keytlr, new_tlr);
}

void guest_thread_init_bare(void) {
    pthread_once(&g_keyown_once, own_key_init);
    pthread_setspecific(g_keygate, (void *)dm_gate);
    pthread_setspecific(g_key18, 0);
    pthread_setspecific(g_keyown, NULL);
}

void guest_thread_init(void) {
    pthread_setspecific(g_keygate, (void *)dm_gate);
    pthread_setspecific(g_key18, 0);
    pthread_once(&g_keyown_once, own_key_init);
    uintptr_t prev = (uintptr_t)pthread_getspecific(g_keyown);
    pthread_mutex_lock(&g_tls_mu);
    tls_arena_ensure_locked();
    if (prev >= 1 && prev < TLS_MAX_SLOTS) g_tls_used[prev] = 0;
    uintptr_t idx = 0;
    for (uint32_t i = 1; i < TLS_MAX_SLOTS; i++) {
        if (!g_tls_used[i]) { g_tls_used[i] = 1; idx = i; break; }
    }
    if (!idx) { pthread_mutex_unlock(&g_tls_mu); die("guest TLS arena exhausted (>%u threads)", TLS_MAX_SLOTS - 1); }
    if ((uint32_t)(idx + 1) > g_tls_hw) g_tls_hw = (uint32_t)(idx + 1);
    uint8_t *slot_base = g_tls_arena + idx * TLS_SLOT_STRIDE;
    pthread_mutex_unlock(&g_tls_mu);

    uint8_t *tls = slot_base;
    uint8_t *tlr = slot_base + TLS_SIZE;
    memset(tls, 0, TLS_SIZE);
    memset(tlr, 0, TLR_SIZE + THREAD_OBJ_SIZE);
    *(void **)(tlr + 0x1f8) = tlr + TLR_SIZE;               // current thread object
    pthread_setspecific(g_keytls, tls);
    pthread_setspecific(g_keytlr, tlr);
    pthread_setspecific(g_keyown, (void *)idx);
}
