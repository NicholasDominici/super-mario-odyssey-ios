// Native Save States ("Suspend Points") core engine for nxnative / super-mario-odyssey-ios.
// Coordinates stop-the-world guest pausing, LZ4-compressed resident-page guest
// memory snapshots (restored in-place for zero-copy Metal buffer coherence),
// Horizon thread/kernel/clock restoration, APFS save-dir cloning, NVN/Metal GPU
// VRAM capture/restore, and slot metadata + thumbnails.
#include "dm.h"
#include "hle_savestate.h"
#include <compression.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// Weak defaults for host-only unit tests (strong Metal implementations live in dm/gfx/nvn/nvn_savestate.m)
__attribute__((weak)) void dm_nvn_ss_drain(void) {}
__attribute__((weak)) dm_ss_gpu_t *dm_nvn_ss_capture(uint32_t *tex_count_out, uint64_t *raw_bytes_out, uint64_t *comp_bytes_out) {
    if (tex_count_out) *tex_count_out = 0;
    if (raw_bytes_out) *raw_bytes_out = 0;
    if (comp_bytes_out) *comp_bytes_out = 0;
    return NULL;
}
__attribute__((weak)) int dm_nvn_ss_restore(const dm_ss_gpu_t *gpu) { (void)gpu; return 1; }
__attribute__((weak)) void dm_nvn_ss_free(dm_ss_gpu_t *gpu) { (void)gpu; }
__attribute__((weak)) int dm_nvn_ss_capture_thumb(const char *path_jpg) { (void)path_jpg; return 0; }

// ---- LZ4 Compressed Guest Memory Snapshot ----
// Each span is split into chunks of up to SS_CHUNK_PAGES resident non-zero host pages.
// Untouched or all-zero pages are omitted from the LZ4 payload and zeroed in-place on restore
// only when the corresponding live page became resident/non-zero after the snapshot.
#define SS_CHUNK_PAGES 256u   // 256 * 16 KiB = 4 MiB uncompressed per LZ4 block

typedef struct {
    uintptr_t base;
    size_t size;
    uint32_t kind;
    size_t npages;
    uint64_t *nonzero_bits;   // 1 bit per host page: 1 = stored in chunks, 0 = zero at snapshot time
    size_t nonzero_count;
} ss_span_rec_t;

typedef struct {
    uint32_t span_idx;
    uint32_t page_count;
    uint32_t *page_indices;   // which host pages inside span_idx this chunk holds
    uint8_t *lz4_data;
    size_t lz4_size;
    size_t raw_size;
} ss_chunk_t;

typedef struct {
    size_t page_size;
    int n_spans;
    ss_span_rec_t *spans;
    int n_chunks;
    int cap_chunks;
    ss_chunk_t *chunks;
    uint64_t total_raw;
    uint64_t total_comp;
} ss_mem_snap_t;

typedef struct {
    int occupied;
    int live_in_ram;
    dm_ss_slot_info_t info;
    uint64_t saved_guest_ns;
    uint64_t saved_frame;
    dm_cpu_ctx_t caller_ctx;
    dm_ss_svc_state_t svc;
    dm_ss_world_t world;
    ss_mem_snap_t mem;
    dm_ss_gpu_t *gpu;
} ss_slot_t;

static pthread_mutex_t g_ss_mu = PTHREAD_MUTEX_INITIALIZER;
static ss_slot_t g_slots[DM_SS_MAX_SLOTS + 1];
static char g_ss_dir[1024];
static char g_ss_title_id[64];
static char g_ss_game_title[128];
static uint64_t g_ss_session_id;
static int g_ss_inited;
static int g_ss_last_slot = 1;

// Pending async UI request processed cleanly at the next nvnQueuePresentTexture safepoint
static _Atomic int g_ss_req_kind;   // 0=none, 1=save, 2=load
static int g_ss_req_slot;
static dm_ss_cb_t g_ss_req_cb;
static void *g_ss_req_user;
static dm_ss_notify_fn g_ss_notify;

// Dedicated 256 KiB host scratch stack used during Load State so restoring guest stacks
// never clobbers the C stack frame executing the restore.
#define SS_SCRATCH_STACK_SIZE (256 * 1024)
static uint8_t *g_ss_scratch_stack;

static int page_is_zero(const uint8_t *p, size_t n) {
    const uint64_t *w = (const uint64_t *)p;
    size_t nw = n / sizeof(uint64_t);
    uint64_t acc = 0;
    for (size_t i = 0; i < nw; i++) acc |= w[i];
    return acc == 0;
}

static void ss_mem_free(ss_mem_snap_t *m) {
    if (!m) return;
    for (int i = 0; i < m->n_spans; i++) free(m->spans[i].nonzero_bits);
    free(m->spans);
    for (int i = 0; i < m->n_chunks; i++) {
        free(m->chunks[i].page_indices);
        free(m->chunks[i].lz4_data);
    }
    free(m->chunks);
    memset(m, 0, sizeof *m);
}

static int ss_mem_push_chunk(ss_mem_snap_t *m, uint32_t span_idx, const uint32_t *pidx, uint32_t cnt, const uint8_t *raw, size_t raw_sz) {
    if (m->n_chunks == m->cap_chunks) {
        int nc = m->cap_chunks ? m->cap_chunks * 2 : 64;
        ss_chunk_t *p = realloc(m->chunks, (size_t)nc * sizeof *p);
        if (!p) return 0;
        m->chunks = p;
        m->cap_chunks = nc;
    }
    size_t dst_cap = raw_sz + (raw_sz / 16) + 4096;
    uint8_t *comp = malloc(dst_cap);
    if (!comp) return 0;
    size_t csz = compression_encode_buffer(comp, dst_cap, raw, raw_sz, NULL, COMPRESSION_LZ4);
    if (csz == 0 || csz >= raw_sz) {
        // Incompressible chunk: store uncompressed with lz4_size == raw_size sentinel
        memcpy(comp, raw, raw_sz);
        csz = raw_sz;
    }
    uint8_t *shrunk = realloc(comp, csz ? csz : 1);
    if (shrunk) comp = shrunk;

    uint32_t *idx_copy = malloc((size_t)cnt * sizeof(uint32_t));
    if (!idx_copy) { free(comp); return 0; }
    memcpy(idx_copy, pidx, (size_t)cnt * sizeof(uint32_t));

    m->chunks[m->n_chunks++] = (ss_chunk_t){
        .span_idx = span_idx,
        .page_count = cnt,
        .page_indices = idx_copy,
        .lz4_data = comp,
        .lz4_size = csz,
        .raw_size = raw_sz,
    };
    m->total_raw += raw_sz;
    m->total_comp += csz;
    return 1;
}

static int ss_mem_capture(ss_mem_snap_t *out) {
    memset(out, 0, sizeof *out);
    size_t pg = (size_t)getpagesize();
    out->page_size = pg;

    dm_ss_mem_span_t raw_spans[2048];
    int n_raw = dm_svc_ss_enum_spans(raw_spans, 2048);
    if (n_raw <= 0) return 1;

    out->spans = calloc((size_t)n_raw, sizeof(ss_span_rec_t));
    if (!out->spans) return 0;
    out->n_spans = n_raw;

    uint8_t *staging = malloc(SS_CHUNK_PAGES * pg);
    uint32_t *pidx = malloc(SS_CHUNK_PAGES * sizeof(uint32_t));
    if (!staging || !pidx) { free(staging); free(pidx); ss_mem_free(out); return 0; }

    for (int s = 0; s < n_raw; s++) {
        uintptr_t lo = raw_spans[s].base & ~(pg - 1);
        uintptr_t hi = (raw_spans[s].base + raw_spans[s].size + pg - 1) & ~(pg - 1);
        size_t sz = hi > lo ? (size_t)(hi - lo) : 0;
        size_t np = sz / pg;
        ss_span_rec_t *sr = &out->spans[s];
        sr->base = lo;
        sr->size = sz;
        sr->kind = raw_spans[s].kind;
        sr->npages = np;
        if (!np) continue;
        sr->nonzero_bits = calloc((np + 63) / 64, sizeof(uint64_t));
        char *vec = malloc(np);
        if (!sr->nonzero_bits || !vec) { free(vec); free(staging); free(pidx); ss_mem_free(out); return 0; }
        int have_mc = (mincore((void *)lo, sz, vec) == 0);

        uint32_t chunk_cnt = 0;
        for (size_t p = 0; p < np; p++) {
            if (have_mc && !(vec[p] & 1)) continue;   // page not resident -> zero
            const uint8_t *addr = (const uint8_t *)(lo + p * pg);
            if (page_is_zero(addr, pg)) continue;
            sr->nonzero_bits[p >> 6] |= UINT64_C(1) << (p & 63);
            sr->nonzero_count++;
            memcpy(staging + (size_t)chunk_cnt * pg, addr, pg);
            pidx[chunk_cnt++] = (uint32_t)p;
            if (chunk_cnt == SS_CHUNK_PAGES) {
                if (!ss_mem_push_chunk(out, (uint32_t)s, pidx, chunk_cnt, staging, (size_t)chunk_cnt * pg)) {
                    free(vec); free(staging); free(pidx); ss_mem_free(out); return 0;
                }
                chunk_cnt = 0;
            }
        }
        if (chunk_cnt > 0) {
            if (!ss_mem_push_chunk(out, (uint32_t)s, pidx, chunk_cnt, staging, (size_t)chunk_cnt * pg)) {
                free(vec); free(staging); free(pidx); ss_mem_free(out); return 0;
            }
        }
        free(vec);
    }

    free(staging);
    free(pidx);
    return 1;
}

static int ss_mem_restore(const ss_mem_snap_t *m) {
    if (!m || !m->page_size) return 1;
    size_t pg = m->page_size;
    uint8_t *staging = malloc(SS_CHUNK_PAGES * pg);
    if (!staging) return 0;

    // 1. Zero out any currently-resident non-zero pages that were zero at snapshot time (in-place!)
    for (int s = 0; s < m->n_spans; s++) {
        const ss_span_rec_t *sr = &m->spans[s];
        if (!sr->npages || !sr->nonzero_bits) continue;
        char *vec = malloc(sr->npages);
        int have_mc = vec && (mincore((void *)sr->base, sr->size, vec) == 0);
        for (size_t p = 0; p < sr->npages; p++) {
            if ((sr->nonzero_bits[p >> 6] >> (p & 63)) & 1u) continue;
            if (have_mc && !(vec[p] & 1)) continue;   // already unresident zero
            uint8_t *addr = (uint8_t *)(sr->base + p * pg);
            if (!page_is_zero(addr, pg)) memset(addr, 0, pg);
        }
        free(vec);
    }

    // 2. Decompress each LZ4 chunk and write only changed pages IN-PLACE (keeps zero-copy MTLBuffers coherent!)
    for (int c = 0; c < m->n_chunks; c++) {
        const ss_chunk_t *ch = &m->chunks[c];
        const ss_span_rec_t *sr = &m->spans[ch->span_idx];
        const uint8_t *src = NULL;
        if (ch->lz4_size == ch->raw_size) {
            src = ch->lz4_data;
        } else {
            size_t dec = compression_decode_buffer(staging, ch->raw_size, ch->lz4_data, ch->lz4_size, NULL, COMPRESSION_LZ4);
            if (dec != ch->raw_size) {
                LOG("[RED] savestate: LZ4 decode mismatch chunk %d (%zu != %zu)", c, dec, ch->raw_size);
                free(staging);
                return 0;
            }
            src = staging;
        }
        for (uint32_t i = 0; i < ch->page_count; i++) {
            uint8_t *dst = (uint8_t *)(sr->base + (size_t)ch->page_indices[i] * pg);
            const uint8_t *sp = src + (size_t)i * pg;
            if (memcmp(dst, sp, pg) != 0) memcpy(dst, sp, pg);
        }
    }

    free(staging);
    return 1;
}

static void ss_slot_clear_ram(ss_slot_t *s) {
    dm_svc_ss_free(&s->svc);
    dm_thr_ss_free_world(&s->world);
    ss_mem_free(&s->mem);
    if (s->gpu) { dm_nvn_ss_free(s->gpu); s->gpu = NULL; }
    s->live_in_ram = 0;
    s->info.live_session = 0;
}

static void mkdir_p(const char *path) {
    char tmp[1200];
    strlcpy(tmp, path, sizeof tmp);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') { *p = 0; mkdir(tmp, 0755); *p = '/'; }
    }
    mkdir(tmp, 0755);
}

static void slot_dir_path(int slot, char *out, size_t n) {
    snprintf(out, n, "%s/slot_%02d", g_ss_dir, slot);
}

static void write_slot_meta(int slot, const dm_ss_slot_info_t *info) {
    if (!g_ss_dir[0]) return;
    char dir[1200], path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    mkdir_p(dir);
    snprintf(path, sizeof path, "%s/meta.json", dir);
    FILE *f = fopen(path, "w");
    if (!f) return;
    fprintf(f,
        "{\n"
        "  \"slot\": %d,\n"
        "  \"session_id\": %llu,\n"
        "  \"timestamp_unix\": %llu,\n"
        "  \"guest_ns\": %llu,\n"
        "  \"frame_count\": %llu,\n"
        "  \"compressed_bytes\": %llu,\n"
        "  \"raw_bytes\": %llu,\n"
        "  \"thread_count\": %u,\n"
        "  \"gpu_tex_count\": %u,\n"
        "  \"title\": \"%s\",\n"
        "  \"label\": \"%s\"\n"
        "}\n",
        info->slot,
        (unsigned long long)g_ss_session_id,
        (unsigned long long)info->timestamp_unix,
        (unsigned long long)info->guest_ns,
        (unsigned long long)info->frame_count,
        (unsigned long long)info->compressed_bytes,
        (unsigned long long)info->raw_bytes,
        info->thread_count,
        info->gpu_tex_count,
        info->title,
        info->label);
    fclose(f);
}

static void load_slot_meta_from_disk(int slot) {
    if (!g_ss_dir[0]) return;
    char dir[1200], mpath[1280], tpath[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(mpath, sizeof mpath, "%s/meta.json", dir);
    FILE *f = fopen(mpath, "r");
    if (!f) return;
    char buf[4096];
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[n] = 0;

    ss_slot_t *s = &g_slots[slot];
    s->occupied = 1;
    s->live_in_ram = 0;
    memset(&s->info, 0, sizeof s->info);
    s->info.slot = slot;
    s->info.occupied = 1;
    s->info.live_session = 0;

    unsigned long long ull = 0; unsigned u = 0;
    char *p;
    if ((p = strstr(buf, "\"timestamp_unix\"")) && sscanf(p, "\"timestamp_unix\"%*[^0-9]%llu", &ull) == 1) s->info.timestamp_unix = ull;
    if ((p = strstr(buf, "\"guest_ns\"")) && sscanf(p, "\"guest_ns\"%*[^0-9]%llu", &ull) == 1) s->info.guest_ns = ull;
    if ((p = strstr(buf, "\"frame_count\"")) && sscanf(p, "\"frame_count\"%*[^0-9]%llu", &ull) == 1) s->info.frame_count = ull;
    if ((p = strstr(buf, "\"compressed_bytes\"")) && sscanf(p, "\"compressed_bytes\"%*[^0-9]%llu", &ull) == 1) s->info.compressed_bytes = ull;
    if ((p = strstr(buf, "\"raw_bytes\"")) && sscanf(p, "\"raw_bytes\"%*[^0-9]%llu", &ull) == 1) s->info.raw_bytes = ull;
    if ((p = strstr(buf, "\"thread_count\"")) && sscanf(p, "\"thread_count\"%*[^0-9]%u", &u) == 1) s->info.thread_count = u;
    if ((p = strstr(buf, "\"gpu_tex_count\"")) && sscanf(p, "\"gpu_tex_count\"%*[^0-9]%u", &u) == 1) s->info.gpu_tex_count = u;
    strlcpy(s->info.title, g_ss_game_title, sizeof s->info.title);

    snprintf(tpath, sizeof tpath, "%s/thumb.jpg", dir);
    if (access(tpath, R_OK) == 0) strlcpy(s->info.thumb_path, tpath, sizeof s->info.thumb_path);
    else {
        snprintf(tpath, sizeof tpath, "%s/thumb.ppm", dir);
        if (access(tpath, R_OK) == 0) strlcpy(s->info.thumb_path, tpath, sizeof s->info.thumb_path);
    }
}

static void write_ppm_thumb(const char *path, const uint8_t *rgba, int w, int h) {
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fprintf(f, "P6\n%d %d\n255\n", w, h);
    for (int i = 0; i < w * h; i++) {
        fwrite(rgba + i * 4, 1, 3, f);
    }
    fclose(f);
}

void dm_ss_init(const char *dir, const char *title_id, const char *game_title) {
    pthread_mutex_lock(&g_ss_mu);
    if (title_id && *title_id) strlcpy(g_ss_title_id, title_id, sizeof g_ss_title_id);
    else if (!g_ss_title_id[0]) strlcpy(g_ss_title_id, "default", sizeof g_ss_title_id);

    if (game_title && *game_title) strlcpy(g_ss_game_title, game_title, sizeof g_ss_game_title);
    else if (!g_ss_game_title[0]) strlcpy(g_ss_game_title, "Game", sizeof g_ss_game_title);

    if (dir && *dir) {
        strlcpy(g_ss_dir, dir, sizeof g_ss_dir);
    } else if (!g_ss_dir[0]) {
        const char *env = getenv("DM_SAVESTATE_DIR");
        if (env && *env) {
            strlcpy(g_ss_dir, env, sizeof g_ss_dir);
        } else {
            const char *sdir = getenv("DM_SAVE");
            if (!sdir || !*sdir) sdir = getenv("DM_SAVE_DIR");
            if (sdir && *sdir) snprintf(g_ss_dir, sizeof g_ss_dir, "%s/../savestates/%s", sdir, g_ss_title_id);
            else snprintf(g_ss_dir, sizeof g_ss_dir, "/tmp/dm_savestates/%s", g_ss_title_id);
        }
    }
    mkdir_p(g_ss_dir);
    if (!g_ss_session_id) g_ss_session_id = now_ns() ^ ((uint64_t)getpid() << 32);
    if (!g_ss_scratch_stack) g_ss_scratch_stack = malloc(SS_SCRATCH_STACK_SIZE);

    if (!g_ss_inited) {
        g_ss_inited = 1;
        for (int i = 0; i <= DM_SS_MAX_SLOTS; i++) load_slot_meta_from_disk(i);
    }
    pthread_mutex_unlock(&g_ss_mu);
    LOG("savestate: initialized dir=%s title=%s (%s)", g_ss_dir, g_ss_game_title, g_ss_title_id);
}

static void ss_ensure_init(void) {
    if (!g_ss_inited) dm_ss_init(NULL, NULL, NULL);
}

void dm_ss_set_notify(dm_ss_notify_fn fn) {
    pthread_mutex_lock(&g_ss_mu);
    g_ss_notify = fn;
    pthread_mutex_unlock(&g_ss_mu);
}

int dm_ss_request_save(int slot, dm_ss_cb_t cb, void *user) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (atomic_load(&g_ss_req_kind) != 0) { pthread_mutex_unlock(&g_ss_mu); return 0; }
    g_ss_req_slot = slot;
    g_ss_req_cb = cb;
    g_ss_req_user = user;
    atomic_store(&g_ss_req_kind, 1);
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_request_load(int slot, dm_ss_cb_t cb, void *user) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (!g_slots[slot].occupied || !g_slots[slot].live_in_ram) {
        pthread_mutex_unlock(&g_ss_mu);
        if (cb) cb(slot, 1, 0, "Slot is from an earlier session or empty", user);
        return 0;
    }
    if (atomic_load(&g_ss_req_kind) != 0) { pthread_mutex_unlock(&g_ss_mu); return 0; }
    g_ss_req_slot = slot;
    g_ss_req_cb = cb;
    g_ss_req_user = user;
    atomic_store(&g_ss_req_kind, 2);
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_delete_slot(int slot) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    ss_slot_clear_ram(&g_slots[slot]);
    g_slots[slot].occupied = 0;
    memset(&g_slots[slot].info, 0, sizeof g_slots[slot].info);
    char dir[1200], p[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(p, sizeof p, "%s/meta.json", dir); unlink(p);
    snprintf(p, sizeof p, "%s/thumb.jpg", dir); unlink(p);
    snprintf(p, sizeof p, "%s/thumb.ppm", dir); unlink(p);
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_get_slot_info(int slot, dm_ss_slot_info_t *out) {
    ss_ensure_init();
    if (!out || slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (g_slots[slot].occupied) {
        *out = g_slots[slot].info;
        out->live_session = g_slots[slot].live_in_ram;
    } else {
        memset(out, 0, sizeof *out);
        out->slot = slot;
    }
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_list_slots(dm_ss_slot_info_t *out, int max_slots) {
    ss_ensure_init();
    int n = max_slots < (DM_SS_MAX_SLOTS + 1) ? max_slots : (DM_SS_MAX_SLOTS + 1);
    for (int i = 0; i < n; i++) dm_ss_get_slot_info(i, &out[i]);
    return n;
}

int dm_ss_find_next_empty_slot(void) {
    ss_ensure_init();
    pthread_mutex_lock(&g_ss_mu);
    int res = 1;
    for (int i = 1; i <= DM_SS_MAX_SLOTS; i++) {
        if (!g_slots[i].occupied) { res = i; break; }
    }
    pthread_mutex_unlock(&g_ss_mu);
    return res;
}

int dm_ss_last_slot(void) { return g_ss_last_slot; }

// ---- Core Save Execution (runs on the presenting / guest thread) ----
int dm_ss_save_now(int slot, const uint8_t *rgba_thumb, int thumb_w, int thumb_h) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    uint64_t t0 = now_ns();

    // Capture caller's return context BEFORE saving guest memory!
    // When dm_ss_load_now later restores this slot, dm_ctx_restore(&slot->caller_ctx)
    // resumes execution RIGHT HERE with resumed == 1!
    dm_cpu_ctx_t caller_ctx;
    memset(&caller_ctx, 0, sizeof caller_ctx);
    caller_ctx.x18_slot = (uint64_t)(uintptr_t)pthread_getspecific(g_key18);
    caller_ctx.tls_slot = (uint64_t)(uintptr_t)pthread_getspecific(g_keytls);
    caller_ctx.tlr_slot = (uint64_t)(uintptr_t)pthread_getspecific(g_keytlr);
    int resumed = dm_ctx_capture(&caller_ctx);
    if (resumed) {
        // We just teleported back from dm_ss_load_now! World is already resumed & restored.
        return 2;
    }

    // 1. Freeze guest clock and drain GPU cleanly
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 1);
    dm_nvn_ss_drain();

    // 2. Stop all other guest threads cleanly
    dm_ss_world_t world;
    if (!dm_thr_ss_stop_world(&world)) {
        guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);
        return 0;
    }

    // 3. Snapshot guest clock, SVC memory maps, guest RAM (LZ4), NVN GPU VRAM, and APFS save dir
    uint64_t saved_ns = 0, saved_frame = 0;
    dm_clock_ss_save(&saved_ns, &saved_frame);

    dm_ss_svc_state_t svc;
    int ok = dm_svc_ss_save(&svc);

    ss_mem_snap_t mem;
    memset(&mem, 0, sizeof mem);
    if (ok) ok = ss_mem_capture(&mem);

    uint32_t gpu_tex = 0; uint64_t gpu_raw = 0, gpu_comp = 0;
    dm_ss_gpu_t *gpu = ok ? dm_nvn_ss_capture(&gpu_tex, &gpu_raw, &gpu_comp) : NULL;

    char dir[1200], tpath[1280];
    slot_dir_path(slot, dir, sizeof dir);
    mkdir_p(dir);
    if (ok) dm_fs_ss_save(dir);

    tpath[0] = 0;
    if (ok) {
        if (rgba_thumb && thumb_w > 0 && thumb_h > 0) {
            snprintf(tpath, sizeof tpath, "%s/thumb.ppm", dir);
            write_ppm_thumb(tpath, rgba_thumb, thumb_w, thumb_h);
        } else {
            snprintf(tpath, sizeof tpath, "%s/thumb.jpg", dir);
            if (!dm_nvn_ss_capture_thumb(tpath)) tpath[0] = 0;
        }
    }

    // 4. Resume guest threads & clock right away
    dm_thr_ss_resume_world();
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);

    if (!ok) {
        dm_svc_ss_free(&svc);
        dm_thr_ss_free_world(&world);
        ss_mem_free(&mem);
        dm_nvn_ss_free(gpu);
        return 0;
    }

    // 5. Commit slot into live table and write metadata JSON
    pthread_mutex_lock(&g_ss_mu);
    ss_slot_t *dst = &g_slots[slot];
    ss_slot_clear_ram(dst);
    dst->occupied = 1;
    dst->live_in_ram = 1;
    dst->saved_guest_ns = saved_ns;
    dst->saved_frame = saved_frame;
    dst->caller_ctx = caller_ctx;
    dst->svc = svc;
    dst->world = world;
    dst->mem = mem;
    dst->gpu = gpu;
    memset(&dst->info, 0, sizeof dst->info);
    dst->info.slot = slot;
    dst->info.occupied = 1;
    dst->info.live_session = 1;
    dst->info.timestamp_unix = (uint64_t)time(NULL);
    dst->info.guest_ns = saved_ns;
    dst->info.frame_count = saved_frame;
    dst->info.raw_bytes = mem.total_raw + gpu_raw;
    dst->info.compressed_bytes = mem.total_comp + gpu_comp;
    dst->info.thread_count = (uint32_t)world.n_threads;
    dst->info.gpu_tex_count = gpu_tex;
    strlcpy(dst->info.thumb_path, tpath, sizeof dst->info.thumb_path);
    strlcpy(dst->info.title, g_ss_game_title, sizeof dst->info.title);
    if (slot == DM_SS_QUICK_SLOT) strlcpy(dst->info.label, "Quick Save", sizeof dst->info.label);
    else snprintf(dst->info.label, sizeof dst->info.label, "Slot %d", slot);
    write_slot_meta(slot, &dst->info);
    if (slot > 0) g_ss_last_slot = slot;
    pthread_mutex_unlock(&g_ss_mu);

    double ms = (double)(now_ns() - t0) / 1e6;
    LOG("savestate: saved slot %d in %.1f ms (%.1f MB -> %.1f MB LZ4, %u threads, %u GPU textures)",
        slot, ms, (mem.total_raw + gpu_raw) / 1048576.0, (mem.total_comp + gpu_comp) / 1048576.0,
        (unsigned)world.n_threads, gpu_tex);
    return 1;
}

// ---- Core Load Execution (runs on dedicated host scratch stack!) ----
typedef struct {
    int slot;
    uint64_t t0;
    dm_ss_cb_t cb;
    void *user;
    dm_ss_notify_fn notify;
} ss_load_args_t;

static ss_load_args_t g_load_args;

static void ss_load_on_scratch(void *arg) {
    ss_load_args_t *a = (ss_load_args_t *)arg;
    int slot = a->slot;

    // 1. Freeze guest clock and drain GPU cleanly
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 1);
    dm_nvn_ss_drain();

    // 2. Stop all current guest threads cleanly
    if (!dm_thr_ss_stop_world(NULL)) {
        guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);
        if (a->cb) a->cb(slot, 1, 0, "Could not pause guest threads", a->user);
        if (a->notify) a->notify(slot, 1, 0, "Load failed");
        die("savestate: stop-the-world failed on load");
    }

    pthread_mutex_lock(&g_ss_mu);
    const ss_slot_t *s = &g_slots[slot];
    dm_cpu_ctx_t target_ctx = s->caller_ctx;
    uint64_t saved_ns = s->saved_guest_ns;
    uint64_t saved_frame = s->saved_frame;
    char dir[1200];
    slot_dir_path(slot, dir, sizeof dir);

    // 3. Restore SVC mappings & guest RAM IN-PLACE (zero-copy Metal pool safe!)
    int ok = dm_svc_ss_restore(&s->svc);
    if (ok) ok = ss_mem_restore(&s->mem);

    // 4. Restore guest monotonic clock & APFS save dir
    if (ok) {
        dm_clock_ss_restore(saved_ns, saved_frame);
        dm_fs_ss_restore(dir);
    }

    // 5. Restore NVN / Metal GPU state & VRAM render targets
    if (ok && s->gpu) ok = dm_nvn_ss_restore(s->gpu);

    // 6. Reconcile guest threads & Horizon kernel handles/events
    if (ok) ok = dm_thr_ss_restore_world(&s->world);
    pthread_mutex_unlock(&g_ss_mu);

    // 7. Resume all guest threads & unfreeze clock
    dm_thr_ss_resume_world();
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);

    double ms = (double)(now_ns() - a->t0) / 1e6;
    char msg[128];
    if (slot == DM_SS_QUICK_SLOT) snprintf(msg, sizeof msg, "Resumed Quick Save (%.0f ms)", ms);
    else snprintf(msg, sizeof msg, "Resumed Slot %d (%.0f ms)", slot, ms);
    LOG("savestate: %s (ok=%d)", msg, ok);

    if (a->cb) a->cb(slot, 1, ok, msg, a->user);
    if (a->notify) a->notify(slot, 1, ok, msg);

    // 8. Restore caller's TSD slots & teleport directly into saved caller_ctx!
    pthread_setspecific(g_key18, (void *)(uintptr_t)target_ctx.x18_slot);
    pthread_setspecific(g_keytls, (void *)(uintptr_t)target_ctx.tls_slot);
    pthread_setspecific(g_keytlr, (void *)(uintptr_t)target_ctx.tlr_slot);
    dm_ctx_restore(&target_ctx);
}

int dm_ss_load_now(int slot) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (!g_slots[slot].occupied || !g_slots[slot].live_in_ram) {
        pthread_mutex_unlock(&g_ss_mu);
        return 0;
    }
    if (!g_ss_scratch_stack) g_ss_scratch_stack = malloc(SS_SCRATCH_STACK_SIZE);
    g_load_args = (ss_load_args_t){
        .slot = slot,
        .t0 = now_ns(),
        .cb = NULL,
        .user = NULL,
        .notify = g_ss_notify,
    };
    uint8_t *top = g_ss_scratch_stack + SS_SCRATCH_STACK_SIZE - 64;
    pthread_mutex_unlock(&g_ss_mu);
    // Switches off the guest stack onto the host scratch stack, restores everything,
    // and teleports back into dm_ss_save_now()'s dm_ctx_capture return site (returning 1)!
    dm_stack_call(top, ss_load_on_scratch, &g_load_args);
}

// Present-boundary safepoint called from hle_nvn.c (nvnQueuePresentTexture).
void dm_ss_present_safepoint(void) {
    int kind = atomic_load_explicit(&g_ss_req_kind, memory_order_acquire);
    if (!kind) return;

    pthread_mutex_lock(&g_ss_mu);
    kind = atomic_exchange(&g_ss_req_kind, 0);
    int slot = g_ss_req_slot;
    dm_ss_cb_t cb = g_ss_req_cb;
    void *user = g_ss_req_user;
    dm_ss_notify_fn notify = g_ss_notify;
    g_ss_req_cb = NULL;
    g_ss_req_user = NULL;
    pthread_mutex_unlock(&g_ss_mu);

    if (kind == 1) {
        int rc = dm_ss_save_now(slot, NULL, 0, 0);
        if (rc == 2) return;   // teleported back from a future load_now(); already notified
        int ok = (rc == 1);
        char msg[128];
        if (ok) {
            if (slot == DM_SS_QUICK_SLOT) snprintf(msg, sizeof msg, "Quick State Saved");
            else snprintf(msg, sizeof msg, "Saved to Slot %d", slot);
        } else {
            snprintf(msg, sizeof msg, "Could not save state");
        }
        if (cb) cb(slot, 0, ok, msg, user);
        if (notify) notify(slot, 0, ok, msg);
    } else if (kind == 2) {
        pthread_mutex_lock(&g_ss_mu);
        if (!g_slots[slot].occupied || !g_slots[slot].live_in_ram) {
            pthread_mutex_unlock(&g_ss_mu);
            if (cb) cb(slot, 1, 0, "Slot unavailable", user);
            if (notify) notify(slot, 1, 0, "Slot unavailable");
            return;
        }
        if (!g_ss_scratch_stack) g_ss_scratch_stack = malloc(SS_SCRATCH_STACK_SIZE);
        g_load_args = (ss_load_args_t){
            .slot = slot,
            .t0 = now_ns(),
            .cb = cb,
            .user = user,
            .notify = notify,
        };
        uint8_t *top = g_ss_scratch_stack + SS_SCRATCH_STACK_SIZE - 64;
        pthread_mutex_unlock(&g_ss_mu);
        dm_stack_call(top, ss_load_on_scratch, &g_load_args);
    }
}

// ---- Gamepad navigation & controller toggle shortcut (ZL + ZR + Minus) ----
__attribute__((weak)) void dm_input_hold(int on) { (void)on; }
__attribute__((weak)) void dm_input_peek(uint64_t *buttons, int32_t axes[4]) {
    if (buttons) *buttons = 0;
    if (axes) axes[0] = axes[1] = axes[2] = axes[3] = 0;
}

static _Atomic uintptr_t g_ss_toggle_cb;
static _Atomic int g_ss_combo_held;
static _Atomic uint64_t g_ss_combo_last_ns;

void dm_ss_input_hold(int on) {
    dm_input_hold(on);
}

void dm_ss_input_peek(uint64_t *buttons, int32_t axes[4]) {
    dm_input_peek(buttons, axes);
}

void dm_ss_register_toggle_cb(void (*cb)(void)) {
    atomic_store(&g_ss_toggle_cb, (uintptr_t)cb);
}

void dm_ss_check_pad_shortcut(uint64_t raw_buttons) {
    // ZL (1<<8) + ZR (1<<9) + Minus (1<<11)
    const uint64_t combo = (1ull << 8) | (1ull << 9) | (1ull << 11);
    int down = ((raw_buttons & combo) == combo);
    int prev = atomic_exchange(&g_ss_combo_held, down);
    if (down && !prev) {
        uint64_t t = now_ns();
        uint64_t last = atomic_load(&g_ss_combo_last_ns);
        if (t - last < 250000000ull) return;
        atomic_store(&g_ss_combo_last_ns, t);
        void (*cb)(void) = (void (*)(void))atomic_load(&g_ss_toggle_cb);
        if (cb) cb();
    }
}
