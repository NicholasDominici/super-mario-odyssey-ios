// Native Save States ("Suspend Points") core engine for nxnative / super-mario-odyssey-ios.
// Supports both instant same-session resume and true cross-session (cold-boot) persistence
// via atomic slot_NN/state.bin files:
//   - Stop-the-world guest pausing + audio / audren / GPU quiesce
//   - Host bigstack frame capture & relocated restore (fixes __stack_chk_fail on dm_bigstack)
//   - LZ4-compressed resident-page guest memory snapshots (restored in-place with
//     dm_guest_write_prepare so zero-copy Metal pools & dirty-tracked textures stay coherent)
//   - Mach-O LC_UUID verification + host ASLR slide pointer relocation on cold boot
//   - Horizon threads, kernel events, SystemEvent bindings, monotonic clock, VI vsync
//   - NVN/Metal host registries (pools, texture/sampler tables, dpools, prog keys) + VRAM blit
//   - APFS-cloned save data + mount table & open FileHandle fd restoration
#include "dm.h"
#include "hle_savestate.h"
#include <compression.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

extern uintptr_t __stack_chk_guard;

// Weak defaults for host-only unit tests (strong implementations live in nvn_savestate.m, hle_bigstack.c, hle_audio.c, hle_audren.c, hle_sdk16.c, hle_fs.c, crash.c)
__attribute__((weak)) void dm_nvn_ss_drain(void) {}
__attribute__((weak)) dm_ss_gpu_t *dm_nvn_ss_capture(uint32_t *tex_count_out, uint64_t *raw_bytes_out, uint64_t *comp_bytes_out) {
    if (tex_count_out) *tex_count_out = 0;
    if (raw_bytes_out) *raw_bytes_out = 0;
    if (comp_bytes_out) *comp_bytes_out = 0;
    return NULL;
}
__attribute__((weak)) int dm_nvn_ss_restore(const dm_ss_gpu_t *gpu, int is_cold_boot, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta) {
    (void)gpu; (void)is_cold_boot; (void)saved_img_lo; (void)saved_img_hi; (void)img_delta; return 1;
}
__attribute__((weak)) int dm_nvn_ss_serialize(const dm_ss_gpu_t *gpu, uint8_t **out_buf, size_t *out_len) {
    (void)gpu; if (out_buf) *out_buf = NULL; if (out_len) *out_len = 0; return 1;
}
__attribute__((weak)) dm_ss_gpu_t *dm_nvn_ss_deserialize(const uint8_t *buf, size_t len) { (void)buf; (void)len; return NULL; }
__attribute__((weak)) void dm_nvn_ss_free(dm_ss_gpu_t *gpu) { (void)gpu; }
__attribute__((weak)) int dm_nvn_ss_capture_thumb(const char *path_jpg) { (void)path_jpg; return 0; }
#ifndef DM_HAVE_BIGSTACK
__attribute__((weak)) uintptr_t dm_bigstack_current_top(void) { return 0; }
__attribute__((weak)) uintptr_t dm_bigstack_ensure(void) { return 0; }
#endif
__attribute__((weak)) void dm_guest_write_prepare(void *addr, size_t len) { (void)addr; (void)len; }
__attribute__((weak)) int dm_fs_ss_save_state(uint8_t **buf_out, size_t *len_out) { if (buf_out) *buf_out = NULL; if (len_out) *len_out = 0; return 1; }
__attribute__((weak)) int dm_fs_ss_restore_mounts(const uint8_t *buf, size_t len) { (void)buf; (void)len; return 1; }
__attribute__((weak)) int dm_fs_ss_restore_fds(const uint8_t *buf, size_t len) { (void)buf; (void)len; return 1; }
__attribute__((weak)) void dm_audio_ss_pause(int on) { (void)on; }
__attribute__((weak)) int dm_audio_ss_save(uint8_t **buf_out, size_t *len_out) { if (buf_out) *buf_out = NULL; if (len_out) *len_out = 0; return 1; }
__attribute__((weak)) int dm_audio_ss_restore(const uint8_t *buf, size_t len) { (void)buf; (void)len; return 1; }
__attribute__((weak)) void dm_audren_ss_pause(int on) { (void)on; }
__attribute__((weak)) void dm_audren_ss_save(uint64_t *h0, uint64_t *h1, int *open_out) { if (h0) *h0 = 0; if (h1) *h1 = 0; if (open_out) *open_out = 0; }
__attribute__((weak)) void dm_audren_ss_restore(uint64_t h0, uint64_t h1, int was_open) { (void)h0; (void)h1; (void)was_open; }
__attribute__((weak)) uint64_t dm_vi_ss_get_vsync(void) { return 0; }
__attribute__((weak)) void dm_vi_ss_set_vsync(uint64_t ev) { (void)ev; }
__attribute__((weak)) uintptr_t dm_svc_main_stack_base(void) { return 0; }
__attribute__((weak)) uintptr_t dm_tls_arena_base(void) { return 0; }
extern void dm_tls_ss_adopt_current(uintptr_t tls_addr, uintptr_t tlr_addr);
__attribute__((weak)) void loader_reapply_host_relocs(void) {}

// ---- Mach-O Executable UUID & Host Image Range (for ASLR slide relocation) ----
static void ss_get_exe_info(uint8_t uuid[16], uintptr_t *img_lo, uintptr_t *img_hi) {
    memset(uuid, 0, 16);
    uintptr_t lo = UINTPTR_MAX, hi = 0;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (mh && mh->magic == MH_MAGIC_64) {
        const uint8_t *p = (const uint8_t *)(mh + 1);
        for (uint32_t i = 0; i < mh->ncmds; i++) {
            const struct load_command *lc = (const struct load_command *)p;
            if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
                memcpy(uuid, ((const struct uuid_command *)lc)->uuid, 16);
            } else if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                const struct segment_command_64 *sc = (const struct segment_command_64 *)lc;
                if (sc->vmsize && (!strcmp(sc->segname, "__TEXT") || !strcmp(sc->segname, "__DATA_CONST") || !strcmp(sc->segname, "__DATA"))) {
                    uintptr_t slo = (uintptr_t)((intptr_t)sc->vmaddr + slide);
                    uintptr_t shi = slo + (uintptr_t)sc->vmsize;
                    if (slo < lo) lo = slo;
                    if (shi > hi) hi = shi;
                }
            }
            p += lc->cmdsize;
        }
    }
    if (lo == UINTPTR_MAX) lo = 0;
    if (img_lo) *img_lo = lo;
    if (img_hi) *img_hi = hi;
}

// ---- LZ4 Compressed Guest Memory Snapshot ----
#define SS_CHUNK_PAGES 256u   // 256 * 16 KiB = 4 MiB uncompressed per LZ4 block
#define SS_DISK_MAGIC 0x53534D44u   // "DMSS"
#define SS_DISK_VERSION 3u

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
    char name[16];
    uint64_t base;
    uint64_t size;
} ss_mod_rec_t;

typedef struct {
    int occupied;
    int live_in_ram;
    int has_disk_state;
    int loaded_from_disk;
    dm_ss_slot_info_t info;
    uint8_t exe_uuid[16];
    uint64_t saved_as_base;
    uint64_t saved_as_size;
    uint64_t saved_main_stack_base;
    uint64_t saved_tls_arena_base;
    uint64_t saved_img_lo;
    uint64_t saved_img_hi;
    uint64_t saved_stack_guard;
    uint32_t n_mods;
    ss_mod_rec_t mods[MAX_MOD];
    uint64_t saved_guest_ns;
    uint64_t saved_frame;
    dm_cpu_ctx_t caller_ctx;
    uint64_t caller_bs_top;
    uint8_t *caller_host_stack;
    size_t caller_host_stack_len;
    dm_ss_svc_state_t svc;
    dm_ss_world_t world;
    ss_mem_snap_t mem;
    dm_ss_gpu_t *gpu;
    uint8_t *fs_state;
    size_t fs_state_len;
    uint8_t *audio_state;
    size_t audio_state_len;
    uint64_t audren_h0;
    uint64_t audren_h1;
    int audren_open;
    uint64_t vi_vsync_ev;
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
// and host bigstack never clobbers the C stack frame executing the restore.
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
        // On Darwin (iOS/macOS), XNU's VM compressor moves cold dirty anonymous pages out of
        // physical RAM with MINCORE_PAGED_OUT (0x20) set and MINCORE_INCORE (0x1) CLEARED!
        // Furthermore, module .data spans (kind == 1) on iOS are file-backed COW (__DM*W) where
        // un-faulted pages still hold non-zero initialized data. Only skip anonymous pages (kind != 1)
        // when NEITHER resident, compressed/paged-out, modified, nor copied.
        const unsigned char kLiveMask = MINCORE_INCORE | MINCORE_PAGED_OUT | MINCORE_MODIFIED | MINCORE_MODIFIED_OTHER | MINCORE_COPIED;
        char *vec = (sr->kind != 1) ? malloc(np) : NULL;
        if (!sr->nonzero_bits || (sr->kind != 1 && !vec)) { free(vec); free(staging); free(pidx); ss_mem_free(out); return 0; }
        int have_mc = vec && (mincore((void *)lo, sz, vec) == 0);

        uint32_t chunk_cnt = 0;
        for (size_t p = 0; p < np; p++) {
            if (have_mc && !((unsigned char)vec[p] & kLiveMask)) continue;   // untouched anonymous zero page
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

static void ss_reloc_words(void *buf, size_t nbytes, uint64_t img_lo, uint64_t img_hi, int64_t img_delta) {
    if (!img_delta || img_hi <= img_lo) return;
    uint64_t *w = (uint64_t *)buf;
    size_t nw = nbytes / sizeof(uint64_t);
    for (size_t i = 0; i < nw; i++) {
        uint64_t v = w[i];
        if (v >= img_lo && v < img_hi) w[i] = v + (uint64_t)img_delta;
    }
}

static int ss_mem_restore(const ss_mem_snap_t *m, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta) {
    if (!m || !m->page_size) return 1;
    size_t pg = m->page_size;
    uint8_t *staging = malloc(SS_CHUNK_PAGES * pg);
    if (!staging) return 0;

    // 0. Unprotect any write-protected NVN dirty-tracking pages across all restored spans
    //    and mark them dirty so packaged textures re-upload cleanly without SIGSEGV faults.
    for (int s = 0; s < m->n_spans; s++) {
        const ss_span_rec_t *sr = &m->spans[s];
        if (sr->size) dm_guest_write_prepare((void *)sr->base, sr->size);
    }

    // 1. Zero out any currently-live non-zero pages that were zero at snapshot time (in-place!)
    const unsigned char kLiveMask = MINCORE_INCORE | MINCORE_PAGED_OUT | MINCORE_MODIFIED | MINCORE_MODIFIED_OTHER | MINCORE_COPIED;
    for (int s = 0; s < m->n_spans; s++) {
        const ss_span_rec_t *sr = &m->spans[s];
        if (!sr->npages || !sr->nonzero_bits) continue;
        char *vec = (sr->kind != 1) ? malloc(sr->npages) : NULL;
        int have_mc = vec && (mincore((void *)sr->base, sr->size, vec) == 0);
        for (size_t p = 0; p < sr->npages; p++) {
            if ((sr->nonzero_bits[p >> 6] >> (p & 63)) & 1u) continue;
            if (have_mc && !((unsigned char)vec[p] & kLiveMask)) continue;
            uint8_t *addr = (uint8_t *)(sr->base + p * pg);
            if (!page_is_zero(addr, pg)) memset(addr, 0, pg);
        }
        free(vec);
    }

    // 2. Decompress each LZ4 chunk and write changed pages IN-PLACE (keeps zero-copy MTLBuffers coherent!)
    //    When loading across sessions with a different host ASLR slide (img_delta != 0),
    //    relocate any 8-byte host code/data pointers (HLE GOT slots, NVN thunks) in staging before writing.
    for (int c = 0; c < m->n_chunks; c++) {
        const ss_chunk_t *ch = &m->chunks[c];
        const ss_span_rec_t *sr = &m->spans[ch->span_idx];
        const uint8_t *src = NULL;
        if (ch->lz4_size == ch->raw_size) {
            if (img_delta) {
                memcpy(staging, ch->lz4_data, ch->raw_size);
                ss_reloc_words(staging, ch->raw_size, saved_img_lo, saved_img_hi, img_delta);
                src = staging;
            } else {
                src = ch->lz4_data;
            }
        } else {
            size_t dec = compression_decode_buffer(staging, ch->raw_size, ch->lz4_data, ch->lz4_size, NULL, COMPRESSION_LZ4);
            if (dec != ch->raw_size) {
                LOG("[RED] savestate: LZ4 decode mismatch chunk %d (%zu != %zu)", c, dec, ch->raw_size);
                free(staging);
                return 0;
            }
            if (img_delta) ss_reloc_words(staging, ch->raw_size, saved_img_lo, saved_img_hi, img_delta);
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
    free(s->caller_host_stack); s->caller_host_stack = NULL; s->caller_host_stack_len = 0;
    free(s->fs_state); s->fs_state = NULL; s->fs_state_len = 0;
    free(s->audio_state); s->audio_state = NULL; s->audio_state_len = 0;
    s->live_in_ram = 0;
    s->loaded_from_disk = 0;
    s->info.live_session = s->has_disk_state;
}

static void mkdir_p(const char *path) {
    char tmp[1200];
    strlcpy(tmp, path, sizeof tmp);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') { *p = 0; mkdir(tmp, 0755); *p = '/'; }
    }
    mkdir(tmp, 0755);
}

static void ss_rm_tree_local(const char *path) {
    struct stat st;
    if (lstat(path, &st)) return;
    if (!S_ISDIR(st.st_mode)) { unlink(path); return; }
    DIR *d = opendir(path);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char child[1400];
        snprintf(child, sizeof child, "%s/%s", path, e->d_name);
        ss_rm_tree_local(child);
    }
    closedir(d);
    rmdir(path);
}

static void slot_dir_path(int slot, char *out, size_t n) {
    snprintf(out, n, "%s/slot_%02d", g_ss_dir, slot);
}

// ---- Disk Serialization (slot_NN/state.bin) ----
typedef struct {
    uint32_t magic;
    uint32_t version;
    uint8_t exe_uuid[16];
    uint64_t saved_as_base;
    uint64_t saved_as_size;
    uint64_t saved_main_stack_base;
    uint64_t saved_tls_arena_base;
    uint64_t saved_img_lo;
    uint64_t saved_img_hi;
    uint64_t saved_stack_guard;
    uint32_t n_mods;
    uint32_t _pad0;
    ss_mod_rec_t mods[MAX_MOD];
    uint64_t saved_guest_ns;
    uint64_t saved_frame;
    dm_cpu_ctx_t caller_ctx;
    uint64_t caller_bs_top;
    uint64_t caller_host_stack_len;
    // SVC state header
    uint64_t svc_heap_cur;
    uint64_t svc_alias_hw;
    int64_t svc_alias_mapped;
    uint32_t svc_nmap;
    uint32_t svc_alias_words;
    uint64_t svc_maps_bytes;
    // World header
    uint64_t world_next_id;
    uint64_t world_next_se_id;
    uint32_t world_caller_handle;
    uint32_t world_n_threads;
    uint32_t world_n_events;
    uint32_t _pad1;
    // Memory header
    uint64_t mem_page_size;
    uint32_t mem_n_spans;
    uint32_t mem_n_chunks;
    uint64_t mem_total_raw;
    uint64_t mem_total_comp;
    // Subsystem blob lengths
    uint64_t gpu_blob_len;
    uint64_t fs_state_len;
    uint64_t audio_state_len;
    uint64_t audren_h0;
    uint64_t audren_h1;
    int32_t audren_open;
    uint32_t _pad2;
    uint64_t vi_vsync_ev;
} ss_disk_hdr_t;

static int fw_all(FILE *f, const void *p, size_t n) {
    return n == 0 || fwrite(p, 1, n, f) == n;
}

static int fr_all(FILE *f, void *p, size_t n) {
    return n == 0 || fread(p, 1, n, f) == n;
}

static int ss_write_slot_to_disk(int slot, const ss_slot_t *s) {
    if (!g_ss_dir[0] || !s || !s->live_in_ram) return 0;
    char dir[1200], tmp_path[1280], dst_path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    mkdir_p(dir);
    snprintf(tmp_path, sizeof tmp_path, "%s/state.bin.tmp", dir);
    snprintf(dst_path, sizeof dst_path, "%s/state.bin", dir);

    uint8_t *gpu_blob = NULL;
    size_t gpu_blob_len = 0;
    if (s->gpu && !dm_nvn_ss_serialize(s->gpu, &gpu_blob, &gpu_blob_len)) {
        LOG("[RED] savestate: failed to serialize GPU state for slot %d", slot);
        return 0;
    }

    FILE *f = fopen(tmp_path, "wb");
    if (!f) { free(gpu_blob); return 0; }
    setvbuf(f, NULL, _IOFBF, 262144);

    ss_disk_hdr_t h;
    memset(&h, 0, sizeof h);
    h.magic = SS_DISK_MAGIC;
    h.version = SS_DISK_VERSION;
    memcpy(h.exe_uuid, s->exe_uuid, 16);
    h.saved_as_base = s->saved_as_base;
    h.saved_as_size = s->saved_as_size;
    h.saved_main_stack_base = s->saved_main_stack_base;
    h.saved_tls_arena_base = s->saved_tls_arena_base;
    h.saved_img_lo = s->saved_img_lo;
    h.saved_img_hi = s->saved_img_hi;
    h.saved_stack_guard = s->saved_stack_guard;
    h.n_mods = s->n_mods;
    memcpy(h.mods, s->mods, sizeof h.mods);
    h.saved_guest_ns = s->saved_guest_ns;
    h.saved_frame = s->saved_frame;
    h.caller_ctx = s->caller_ctx;
    h.caller_bs_top = s->caller_bs_top;
    h.caller_host_stack_len = s->caller_host_stack_len;
    h.svc_heap_cur = s->svc.heap_cur;
    h.svc_alias_hw = s->svc.alias_hw;
    h.svc_alias_mapped = s->svc.alias_mapped;
    h.svc_nmap = s->svc.nmap;
    h.svc_alias_words = s->svc.alias_words;
    h.svc_maps_bytes = s->svc.maps_bytes;
    h.world_next_id = s->world.next_id;
    h.world_next_se_id = s->world.next_se_id;
    h.world_caller_handle = s->world.caller_handle;
    h.world_n_threads = (uint32_t)s->world.n_threads;
    h.world_n_events = (uint32_t)s->world.n_events;
    h.mem_page_size = s->mem.page_size;
    h.mem_n_spans = (uint32_t)s->mem.n_spans;
    h.mem_n_chunks = (uint32_t)s->mem.n_chunks;
    h.mem_total_raw = s->mem.total_raw;
    h.mem_total_comp = s->mem.total_comp;
    h.gpu_blob_len = gpu_blob_len;
    h.fs_state_len = s->fs_state_len;
    h.audio_state_len = s->audio_state_len;
    h.audren_h0 = s->audren_h0;
    h.audren_h1 = s->audren_h1;
    h.audren_open = s->audren_open;
    h.vi_vsync_ev = s->vi_vsync_ev;

    int ok = fw_all(f, &h, sizeof h);
    if (ok && s->caller_host_stack_len) ok = fw_all(f, s->caller_host_stack, s->caller_host_stack_len);
    if (ok && s->svc.maps_bytes && s->svc.maps_copy) ok = fw_all(f, s->svc.maps_copy, s->svc.maps_bytes);
    if (ok && s->svc.alias_words && s->svc.alias_bits_copy) ok = fw_all(f, s->svc.alias_bits_copy, (size_t)s->svc.alias_words * sizeof(uint64_t));
    if (ok && s->world.n_threads && s->world.threads) ok = fw_all(f, s->world.threads, (size_t)s->world.n_threads * sizeof(dm_ss_thr_snap_t));
    if (ok && s->world.n_events && s->world.events) ok = fw_all(f, s->world.events, (size_t)s->world.n_events * sizeof(dm_ss_evt_snap_t));

    // Memory spans + chunks
    for (int i = 0; ok && i < s->mem.n_spans; i++) {
        const ss_span_rec_t *sr = &s->mem.spans[i];
        uint64_t sh[5] = { sr->base, sr->size, sr->kind, sr->npages, sr->nonzero_count };
        ok = fw_all(f, sh, sizeof sh);
        if (ok && sr->npages && sr->nonzero_bits) {
            ok = fw_all(f, sr->nonzero_bits, ((sr->npages + 63) / 64) * sizeof(uint64_t));
        }
    }
    for (int i = 0; ok && i < s->mem.n_chunks; i++) {
        const ss_chunk_t *ch = &s->mem.chunks[i];
        uint64_t chh[4] = { ch->span_idx, ch->page_count, ch->lz4_size, ch->raw_size };
        ok = fw_all(f, chh, sizeof chh);
        if (ok && ch->page_count) ok = fw_all(f, ch->page_indices, (size_t)ch->page_count * sizeof(uint32_t));
        if (ok && ch->lz4_size) ok = fw_all(f, ch->lz4_data, ch->lz4_size);
    }

    if (ok && gpu_blob_len) ok = fw_all(f, gpu_blob, gpu_blob_len);
    if (ok && s->fs_state_len) ok = fw_all(f, s->fs_state, s->fs_state_len);
    if (ok && s->audio_state_len) ok = fw_all(f, s->audio_state, s->audio_state_len);

    if (ok && fflush(f) != 0) ok = 0;
    if (fclose(f) != 0) ok = 0;
    free(gpu_blob);

    if (ok && rename(tmp_path, dst_path) == 0) return 1;
    unlink(tmp_path);
    LOG("[RED] savestate: failed to write %s (%s)", dst_path, strerror(errno));
    return 0;
}

static int ss_probe_disk_state(int slot) {
    if (!g_ss_dir[0]) return 0;
    char dir[1200], path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(path, sizeof path, "%s/state.bin", dir);
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    ss_disk_hdr_t h;
    int ok = fr_all(f, &h, sizeof h);
    fclose(f);
    if (!ok || h.magic != SS_DISK_MAGIC || h.version != SS_DISK_VERSION) return 0;
    uint8_t cur_uuid[16];
    ss_get_exe_info(cur_uuid, NULL, NULL);
    if (memcmp(cur_uuid, h.exe_uuid, 16) != 0) {
        LOG("savestate: slot %d state.bin is from a different app build (UUID mismatch)", slot);
        return 0;
    }
    return 1;
}

static int ss_load_slot_from_disk(int slot, char *err_out, size_t err_n) {
    if (err_out && err_n) err_out[0] = 0;
    char dir[1200], path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(path, sizeof path, "%s/state.bin", dir);
    FILE *f = fopen(path, "rb");
    if (!f) {
        if (err_out) snprintf(err_out, err_n, "No saved state file on disk");
        return 0;
    }
    setvbuf(f, NULL, _IOFBF, 262144);

    ss_disk_hdr_t h;
    if (!fr_all(f, &h, sizeof h) || h.magic != SS_DISK_MAGIC || h.version != SS_DISK_VERSION) {
        fclose(f);
        if (err_out) snprintf(err_out, err_n, "Incompatible save state format");
        return 0;
    }

    uint8_t cur_uuid[16];
    ss_get_exe_info(cur_uuid, NULL, NULL);
    if (memcmp(cur_uuid, h.exe_uuid, 16) != 0) {
        fclose(f);
        if (err_out) snprintf(err_out, err_n, "Saved on an older app build");
        return 0;
    }

    uintptr_t cur_as = dm_svc_as_base();
    if (h.saved_as_base && cur_as && cur_as != h.saved_as_base) {
        fclose(f);
        LOG("[RED] savestate: guest AS base mismatch (saved %#llx vs current %#lx)", (unsigned long long)h.saved_as_base, (unsigned long)cur_as);
        if (err_out) snprintf(err_out, err_n, "Memory layout changed since save");
        return 0;
    }
    uintptr_t cur_ms = dm_svc_main_stack_base();
    if (h.saved_main_stack_base && cur_ms && cur_ms != h.saved_main_stack_base) {
        fclose(f);
        LOG("[RED] savestate: main stack base mismatch (saved %#llx vs current %#lx)", (unsigned long long)h.saved_main_stack_base, (unsigned long)cur_ms);
        if (err_out) snprintf(err_out, err_n, "Main stack layout changed since save");
        return 0;
    }
    uintptr_t cur_tls = dm_tls_arena_base();
    if (h.saved_tls_arena_base && cur_tls && cur_tls != h.saved_tls_arena_base) {
        fclose(f);
        LOG("[RED] savestate: TLS arena base mismatch (saved %#llx vs current %#lx)", (unsigned long long)h.saved_tls_arena_base, (unsigned long)cur_tls);
        if (err_out) snprintf(err_out, err_n, "TLS layout changed since save");
        return 0;
    }
    if ((int)h.n_mods == g_nmod) {
        for (uint32_t i = 0; i < h.n_mods && i < MAX_MOD; i++) {
            if ((uint64_t)(uintptr_t)g_mod[i].base != h.mods[i].base) {
                fclose(f);
                LOG("[RED] savestate: module %s base mismatch (saved %#llx vs current %p)", g_mod[i].name, (unsigned long long)h.mods[i].base, g_mod[i].base);
                if (err_out) snprintf(err_out, err_n, "Module layout changed since save");
                return 0;
            }
        }
    }

    ss_slot_t tmp;
    memset(&tmp, 0, sizeof tmp);
    memcpy(tmp.exe_uuid, h.exe_uuid, 16);
    tmp.saved_as_base = h.saved_as_base;
    tmp.saved_as_size = h.saved_as_size;
    tmp.saved_main_stack_base = h.saved_main_stack_base;
    tmp.saved_tls_arena_base = h.saved_tls_arena_base;
    tmp.saved_img_lo = h.saved_img_lo;
    tmp.saved_img_hi = h.saved_img_hi;
    tmp.saved_stack_guard = h.saved_stack_guard;
    tmp.n_mods = h.n_mods;
    memcpy(tmp.mods, h.mods, sizeof tmp.mods);
    tmp.saved_guest_ns = h.saved_guest_ns;
    tmp.saved_frame = h.saved_frame;
    tmp.caller_ctx = h.caller_ctx;
    tmp.caller_bs_top = h.caller_bs_top;
    tmp.audren_h0 = h.audren_h0;
    tmp.audren_h1 = h.audren_h1;
    tmp.audren_open = h.audren_open;
    tmp.vi_vsync_ev = h.vi_vsync_ev;

    int ok = 1;
    if (h.caller_host_stack_len > 0) {
        if (h.caller_host_stack_len > (512u << 10)) ok = 0;
        else {
            tmp.caller_host_stack = malloc((size_t)h.caller_host_stack_len);
            tmp.caller_host_stack_len = (size_t)h.caller_host_stack_len;
            ok = tmp.caller_host_stack && fr_all(f, tmp.caller_host_stack, tmp.caller_host_stack_len);
        }
    }

    // SVC state
    tmp.svc.heap_cur = (size_t)h.svc_heap_cur;
    tmp.svc.alias_hw = h.svc_alias_hw;
    tmp.svc.alias_mapped = h.svc_alias_mapped;
    tmp.svc.nmap = h.svc_nmap;
    tmp.svc.alias_words = h.svc_alias_words;
    tmp.svc.maps_bytes = (size_t)h.svc_maps_bytes;
    if (ok && tmp.svc.maps_bytes) {
        tmp.svc.maps_copy = malloc(tmp.svc.maps_bytes);
        ok = tmp.svc.maps_copy && fr_all(f, tmp.svc.maps_copy, tmp.svc.maps_bytes);
    }
    if (ok && tmp.svc.alias_words) {
        tmp.svc.alias_bits_copy = malloc((size_t)tmp.svc.alias_words * sizeof(uint64_t));
        ok = tmp.svc.alias_bits_copy && fr_all(f, tmp.svc.alias_bits_copy, (size_t)tmp.svc.alias_words * sizeof(uint64_t));
    }

    // World
    tmp.world.next_id = h.world_next_id;
    tmp.world.next_se_id = h.world_next_se_id;
    tmp.world.caller_handle = h.world_caller_handle;
    tmp.world.n_threads = (int)h.world_n_threads;
    tmp.world.n_events = (int)h.world_n_events;
    if (ok && h.world_n_threads) {
        tmp.world.threads = malloc((size_t)h.world_n_threads * sizeof(dm_ss_thr_snap_t));
        ok = tmp.world.threads && fr_all(f, tmp.world.threads, (size_t)h.world_n_threads * sizeof(dm_ss_thr_snap_t));
    }
    if (ok && h.world_n_events) {
        tmp.world.events = malloc((size_t)h.world_n_events * sizeof(dm_ss_evt_snap_t));
        ok = tmp.world.events && fr_all(f, tmp.world.events, (size_t)h.world_n_events * sizeof(dm_ss_evt_snap_t));
    }

    // Memory
    tmp.mem.page_size = (size_t)h.mem_page_size;
    tmp.mem.n_spans = (int)h.mem_n_spans;
    tmp.mem.n_chunks = (int)h.mem_n_chunks;
    tmp.mem.cap_chunks = (int)h.mem_n_chunks;
    tmp.mem.total_raw = h.mem_total_raw;
    tmp.mem.total_comp = h.mem_total_comp;
    if (ok && h.mem_n_spans) {
        tmp.mem.spans = calloc(h.mem_n_spans, sizeof(ss_span_rec_t));
        if (!tmp.mem.spans) ok = 0;
        for (uint32_t i = 0; ok && i < h.mem_n_spans; i++) {
            uint64_t sh[5];
            ok = fr_all(f, sh, sizeof sh);
            if (!ok) break;
            ss_span_rec_t *sr = &tmp.mem.spans[i];
            sr->base = (uintptr_t)sh[0];
            sr->size = (size_t)sh[1];
            sr->kind = (uint32_t)sh[2];
            sr->npages = (size_t)sh[3];
            sr->nonzero_count = (size_t)sh[4];
            if (sr->npages) {
                size_t nb = ((sr->npages + 63) / 64) * sizeof(uint64_t);
                sr->nonzero_bits = malloc(nb);
                ok = sr->nonzero_bits && fr_all(f, sr->nonzero_bits, nb);
            }
        }
    }
    if (ok && h.mem_n_chunks) {
        tmp.mem.chunks = calloc(h.mem_n_chunks, sizeof(ss_chunk_t));
        if (!tmp.mem.chunks) ok = 0;
        for (uint32_t i = 0; ok && i < h.mem_n_chunks; i++) {
            uint64_t chh[4];
            ok = fr_all(f, chh, sizeof chh);
            if (!ok) break;
            ss_chunk_t *ch = &tmp.mem.chunks[i];
            ch->span_idx = (uint32_t)chh[0];
            ch->page_count = (uint32_t)chh[1];
            ch->lz4_size = (size_t)chh[2];
            ch->raw_size = (size_t)chh[3];
            if (ch->page_count) {
                ch->page_indices = malloc((size_t)ch->page_count * sizeof(uint32_t));
                ok = ch->page_indices && fr_all(f, ch->page_indices, (size_t)ch->page_count * sizeof(uint32_t));
            }
            if (ok && ch->lz4_size) {
                ch->lz4_data = malloc(ch->lz4_size);
                ok = ch->lz4_data && fr_all(f, ch->lz4_data, ch->lz4_size);
            }
        }
    }

    // GPU blob
    if (ok && h.gpu_blob_len) {
        uint8_t *gb = malloc((size_t)h.gpu_blob_len);
        ok = gb && fr_all(f, gb, (size_t)h.gpu_blob_len);
        if (ok) {
            tmp.gpu = dm_nvn_ss_deserialize(gb, (size_t)h.gpu_blob_len);
            if (!tmp.gpu) ok = 0;
        }
        free(gb);
    }

    // FS & Audio blobs
    if (ok && h.fs_state_len) {
        tmp.fs_state = malloc((size_t)h.fs_state_len);
        tmp.fs_state_len = (size_t)h.fs_state_len;
        ok = tmp.fs_state && fr_all(f, tmp.fs_state, tmp.fs_state_len);
    }
    if (ok && h.audio_state_len) {
        tmp.audio_state = malloc((size_t)h.audio_state_len);
        tmp.audio_state_len = (size_t)h.audio_state_len;
        ok = tmp.audio_state && fr_all(f, tmp.audio_state, tmp.audio_state_len);
    }

    fclose(f);

    if (!ok) {
        ss_slot_clear_ram(&tmp);
        if (err_out) snprintf(err_out, err_n, "Corrupt save state file");
        return 0;
    }

    pthread_mutex_lock(&g_ss_mu);
    ss_slot_t *dst = &g_slots[slot];
    dm_ss_slot_info_t keep_info = dst->info;
    ss_slot_clear_ram(dst);
    *dst = tmp;
    dst->occupied = 1;
    dst->live_in_ram = 1;
    dst->has_disk_state = 1;
    dst->loaded_from_disk = 1;
    dst->info = keep_info;
    dst->info.occupied = 1;
    dst->info.live_session = 1;
    pthread_mutex_unlock(&g_ss_mu);

    LOG("savestate: loaded slot %d from disk (%.1f MB LZ4, %d threads)", slot, tmp.mem.total_comp / 1048576.0, tmp.world.n_threads);
    return 1;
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

    int disk_ok = ss_probe_disk_state(slot);

    ss_slot_t *s = &g_slots[slot];
    s->occupied = 1;
    s->live_in_ram = 0;
    s->has_disk_state = disk_ok;
    s->loaded_from_disk = 0;
    memset(&s->info, 0, sizeof s->info);
    s->info.slot = slot;
    s->info.occupied = 1;
    s->info.live_session = disk_ok;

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

void dm_ss_evict_ram_for_test(int slot) {
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return;
    pthread_mutex_lock(&g_ss_mu);
    ss_slot_clear_ram(&g_slots[slot]);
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
    if (!g_slots[slot].occupied || (!g_slots[slot].live_in_ram && !g_slots[slot].has_disk_state)) {
        pthread_mutex_unlock(&g_ss_mu);
        if (cb) cb(slot, 1, 0, "Slot is from an older build or empty", user);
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
    g_slots[slot].has_disk_state = 0;
    ss_slot_clear_ram(&g_slots[slot]);
    g_slots[slot].occupied = 0;
    memset(&g_slots[slot].info, 0, sizeof g_slots[slot].info);
    char dir[1200], p[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(p, sizeof p, "%s/meta.json", dir); unlink(p);
    snprintf(p, sizeof p, "%s/state.bin", dir); unlink(p);
    snprintf(p, sizeof p, "%s/state.bin.tmp", dir); unlink(p);
    snprintf(p, sizeof p, "%s/thumb.jpg", dir); unlink(p);
    snprintf(p, sizeof p, "%s/thumb.ppm", dir); unlink(p);
    snprintf(p, sizeof p, "%s/save_snap", dir); ss_rm_tree_local(p);
    snprintf(p, sizeof p, "%s/save_commit_snap", dir); ss_rm_tree_local(p);
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_get_slot_info(int slot, dm_ss_slot_info_t *out) {
    ss_ensure_init();
    if (!out || slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (g_slots[slot].occupied) {
        *out = g_slots[slot].info;
        out->live_session = (g_slots[slot].live_in_ram || g_slots[slot].has_disk_state) ? 1 : 0;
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
// no_stack_protector prevents __stack_chk_fail when resuming via dm_ctx_restore
// across sessions or after host bigstack reuse.
__attribute__((no_stack_protector))
int dm_ss_save_now(int slot, const uint8_t *rgba_thumb, int thumb_w, int thumb_h) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    uint64_t t0 = now_ns();

    // Capture caller's return context BEFORE saving guest memory!
    // When dm_ss_load_now later restores this slot, dm_ctx_restore(&target_ctx)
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

    // Immediately snapshot the live host bigstack slice [caller_ctx.sp .. bs_top) if we are
    // running on dm_bigstack (e.g. inside h_nvnQueuePresentTexture). Subsequent frames overwrite
    // dm_bigstack, so we MUST restore this exact stack slice before dm_ctx_restore(&target_ctx)!
    uintptr_t caller_bs_top = dm_bigstack_current_top();
    uint8_t *caller_host_stack = NULL;
    size_t caller_host_stack_len = 0;
    if (caller_bs_top && caller_ctx.sp < caller_bs_top && (caller_bs_top - caller_ctx.sp) <= (512u << 10)) {
        caller_host_stack_len = (size_t)(caller_bs_top - caller_ctx.sp);
        caller_host_stack = malloc(caller_host_stack_len);
        if (caller_host_stack) {
            memcpy(caller_host_stack, (const void *)(uintptr_t)caller_ctx.sp, caller_host_stack_len);
        } else {
            caller_host_stack_len = 0;
            caller_bs_top = 0;
        }
    } else {
        caller_bs_top = 0;
    }

    // 1. Freeze guest clock, quiesce audio/audren threads, and drain GPU cleanly
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 1);
    dm_audio_ss_pause(1);
    dm_audren_ss_pause(1);
    dm_nvn_ss_drain();

    // 2. Stop all other guest threads cleanly, then drain GPU a second time so any command
    //    buffer submitted during the thread-stop window has fully completed before capture.
    dm_ss_world_t world;
    if (!dm_thr_ss_stop_world(&world)) {
        dm_audren_ss_pause(0);
        dm_audio_ss_pause(0);
        guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);
        free(caller_host_stack);
        return 0;
    }
    dm_nvn_ss_drain();

    // 3. Snapshot guest clock, SVC memory maps, guest RAM (LZ4), NVN GPU registries + VRAM,
    //    FS mounts/fds + APFS save dir, audio/audren/VI state, and Mach-O binary identity.
    uint64_t saved_ns = 0, saved_frame = 0;
    dm_clock_ss_save(&saved_ns, &saved_frame);

    dm_ss_svc_state_t svc;
    int ok = dm_svc_ss_save(&svc);

    ss_mem_snap_t mem;
    memset(&mem, 0, sizeof mem);
    if (ok) ok = ss_mem_capture(&mem);

    uint32_t gpu_tex = 0; uint64_t gpu_raw = 0, gpu_comp = 0;
    dm_ss_gpu_t *gpu = ok ? dm_nvn_ss_capture(&gpu_tex, &gpu_raw, &gpu_comp) : NULL;

    uint8_t *fs_state = NULL; size_t fs_state_len = 0;
    if (ok) dm_fs_ss_save_state(&fs_state, &fs_state_len);

    uint8_t *audio_state = NULL; size_t audio_state_len = 0;
    if (ok) dm_audio_ss_save(&audio_state, &audio_state_len);

    uint64_t audren_h0 = 0, audren_h1 = 0; int audren_open = 0;
    dm_audren_ss_save(&audren_h0, &audren_h1, &audren_open);
    uint64_t vi_vsync_ev = dm_vi_ss_get_vsync();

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

    uint8_t exe_uuid[16];
    uintptr_t img_lo = 0, img_hi = 0;
    ss_get_exe_info(exe_uuid, &img_lo, &img_hi);

    // 4. Resume guest threads, audio, & clock right away
    dm_thr_ss_resume_world();
    dm_audren_ss_pause(0);
    dm_audio_ss_pause(0);
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);

    if (!ok) {
        dm_svc_ss_free(&svc);
        dm_thr_ss_free_world(&world);
        ss_mem_free(&mem);
        dm_nvn_ss_free(gpu);
        free(caller_host_stack);
        free(fs_state);
        free(audio_state);
        return 0;
    }

    // 5. Commit slot into live table, persist state.bin atomically to disk, and write meta.json
    pthread_mutex_lock(&g_ss_mu);
    ss_slot_t *dst = &g_slots[slot];
    dst->has_disk_state = 0;
    ss_slot_clear_ram(dst);
    dst->occupied = 1;
    dst->live_in_ram = 1;
    dst->loaded_from_disk = 0;
    memcpy(dst->exe_uuid, exe_uuid, 16);
    dst->saved_as_base = (uint64_t)dm_svc_as_base();
    dst->saved_as_size = (uint64_t)dm_svc_as_size();
    dst->saved_main_stack_base = (uint64_t)dm_svc_main_stack_base();
    dst->saved_tls_arena_base = (uint64_t)dm_tls_arena_base();
    dst->saved_img_lo = (uint64_t)img_lo;
    dst->saved_img_hi = (uint64_t)img_hi;
    dst->saved_stack_guard = (uint64_t)__stack_chk_guard;
    dst->n_mods = (uint32_t)(g_nmod < MAX_MOD ? g_nmod : MAX_MOD);
    memset(dst->mods, 0, sizeof dst->mods);
    for (uint32_t i = 0; i < dst->n_mods; i++) {
        strlcpy(dst->mods[i].name, g_mod[i].name, sizeof dst->mods[i].name);
        dst->mods[i].base = (uint64_t)(uintptr_t)g_mod[i].base;
        dst->mods[i].size = (uint64_t)g_mod[i].size;
    }
    dst->saved_guest_ns = saved_ns;
    dst->saved_frame = saved_frame;
    dst->caller_ctx = caller_ctx;
    dst->caller_bs_top = (uint64_t)caller_bs_top;
    dst->caller_host_stack = caller_host_stack;
    dst->caller_host_stack_len = caller_host_stack_len;
    dst->svc = svc;
    dst->world = world;
    dst->mem = mem;
    dst->gpu = gpu;
    dst->fs_state = fs_state;
    dst->fs_state_len = fs_state_len;
    dst->audio_state = audio_state;
    dst->audio_state_len = audio_state_len;
    dst->audren_h0 = audren_h0;
    dst->audren_h1 = audren_h1;
    dst->audren_open = audren_open;
    dst->vi_vsync_ev = vi_vsync_ev;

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

    int disk_ok = ss_write_slot_to_disk(slot, dst);
    dst->has_disk_state = disk_ok;
    write_slot_meta(slot, &dst->info);
    if (slot > 0) g_ss_last_slot = slot;
    pthread_mutex_unlock(&g_ss_mu);

    double ms = (double)(now_ns() - t0) / 1e6;
    LOG("savestate: saved slot %d in %.1f ms (%.1f MB -> %.1f MB LZ4, %u threads, %u GPU textures, bigstack=%zu B, disk=%d)",
        slot, ms, (mem.total_raw + gpu_raw) / 1048576.0, (mem.total_comp + gpu_comp) / 1048576.0,
        (unsigned)world.n_threads, gpu_tex, caller_host_stack_len, disk_ok);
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

    // 1. Freeze guest clock, pause audio/audren, and drain GPU cleanly
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 1);
    dm_audio_ss_pause(1);
    dm_audren_ss_pause(1);
    dm_nvn_ss_drain();

    // 2. Stop all current guest threads cleanly, then drain GPU a second time so no
    //    guest-submitted command buffer can race with memory or registry restore.
    if (!dm_thr_ss_stop_world(NULL)) {
        dm_audren_ss_pause(0);
        dm_audio_ss_pause(0);
        guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);
        if (a->cb) a->cb(slot, 1, 0, "Could not pause guest threads", a->user);
        if (a->notify) a->notify(slot, 1, 0, "Load failed");
        die("savestate: stop-the-world failed on load");
    }
    dm_nvn_ss_drain();

    pthread_mutex_lock(&g_ss_mu);
    const ss_slot_t *s = &g_slots[slot];
    int is_cold_boot = s->loaded_from_disk;

    uint8_t cur_uuid[16];
    uintptr_t cur_img_lo = 0, cur_img_hi = 0;
    ss_get_exe_info(cur_uuid, &cur_img_lo, &cur_img_hi);
    int64_t img_delta = (s->saved_img_lo && cur_img_lo) ? (int64_t)cur_img_lo - (int64_t)s->saved_img_lo : 0;

    dm_cpu_ctx_t target_ctx = s->caller_ctx;
    uint64_t saved_ns = s->saved_guest_ns;
    uint64_t saved_frame = s->saved_frame;
    char dir[1200];
    slot_dir_path(slot, dir, sizeof dir);

    // 3. Restore SVC mappings & guest RAM IN-PLACE (with dm_guest_write_prepare & ASLR relocation)
    int ok = dm_svc_ss_restore(&s->svc);
    if (ok) ok = ss_mem_restore(&s->mem, s->saved_img_lo, s->saved_img_hi, img_delta);
    if (ok && is_cold_boot) loader_reapply_host_relocs();

    // 4. Restore guest monotonic clock, FS mounts, APFS save dir, and open FileHandle fds
    if (ok) {
        dm_clock_ss_restore(saved_ns, saved_frame);
        dm_fs_ss_restore_mounts(s->fs_state, s->fs_state_len);
        dm_fs_ss_restore(dir);
        dm_fs_ss_restore_fds(s->fs_state, s->fs_state_len);
    }

    // 5. Restore NVN / Metal GPU registries & VRAM render targets
    if (ok && s->gpu) ok = dm_nvn_ss_restore(s->gpu, is_cold_boot, s->saved_img_lo, s->saved_img_hi, img_delta);

    // 6. Reconcile guest threads & Horizon kernel handles/events, then VI vsync & audio/audren
    if (ok) {
        ok = dm_thr_ss_restore_world(&s->world, s->saved_img_lo, s->saved_img_hi, img_delta);
        if (s->vi_vsync_ev) dm_vi_ss_set_vsync(s->vi_vsync_ev);
        if (s->audio_state && s->audio_state_len) dm_audio_ss_restore(s->audio_state, s->audio_state_len);
        dm_audren_ss_restore(s->audren_h0, s->audren_h1, s->audren_open);
    }

    // 7. Restore caller's host bigstack slice (with bigstack delta, ASLR slide, & stack canary fixup!)
    if (ok && s->caller_host_stack && s->caller_host_stack_len > 0 && s->caller_bs_top) {
        uintptr_t cur_bs_top = dm_bigstack_current_top();
        if (!cur_bs_top) cur_bs_top = dm_bigstack_ensure();
        if (cur_bs_top) {
            int64_t bs_delta = (int64_t)cur_bs_top - (int64_t)s->caller_bs_top;
            uintptr_t dst_sp = (uintptr_t)((int64_t)s->caller_ctx.sp + bs_delta);
            memcpy((void *)dst_sp, s->caller_host_stack, s->caller_host_stack_len);

            uint64_t cur_guard = (uint64_t)__stack_chk_guard;
            uint64_t saved_guard = s->saved_stack_guard;
            uint64_t *words = (uint64_t *)dst_sp;
            size_t nwords = s->caller_host_stack_len / sizeof(uint64_t);
            for (size_t i = 0; i < nwords; i++) {
                uint64_t w = words[i];
                if (bs_delta && w >= s->caller_ctx.sp && w <= s->caller_bs_top) {
                    words[i] = w + (uint64_t)bs_delta;
                } else if (img_delta && w >= s->saved_img_lo && w < s->saved_img_hi) {
                    words[i] = w + (uint64_t)img_delta;
                } else if (saved_guard && saved_guard != cur_guard && w == saved_guard) {
                    words[i] = cur_guard;
                }
            }
            target_ctx.sp = dst_sp;
            for (int i = 0; i < 31; i++) {
                uint64_t v = target_ctx.x[i];
                if (bs_delta && v >= s->caller_ctx.sp && v <= s->caller_bs_top) target_ctx.x[i] = v + (uint64_t)bs_delta;
                else if (img_delta && v >= s->saved_img_lo && v < s->saved_img_hi) target_ctx.x[i] = v + (uint64_t)img_delta;
            }
        }
    } else if (ok && img_delta) {
        for (int i = 0; i < 31; i++) {
            uint64_t v = target_ctx.x[i];
            if (v >= s->saved_img_lo && v < s->saved_img_hi) target_ctx.x[i] = v + (uint64_t)img_delta;
        }
    }
    if (ok && img_delta && target_ctx.pc >= s->saved_img_lo && target_ctx.pc < s->saved_img_hi) {
        target_ctx.pc += (uint64_t)img_delta;
    }
    pthread_mutex_unlock(&g_ss_mu);

    // 8. Resume all guest threads, audio/audren, & unfreeze clock
    dm_thr_ss_resume_world();
    dm_audren_ss_pause(0);
    dm_audio_ss_pause(0);
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);

    double ms = (double)(now_ns() - a->t0) / 1e6;
    char msg[128];
    if (slot == DM_SS_QUICK_SLOT) snprintf(msg, sizeof msg, "Resumed Quick Save (%.0f ms)", ms);
    else snprintf(msg, sizeof msg, "Resumed Slot %d (%.0f ms)", slot, ms);
    LOG("savestate: %s (ok=%d, cold=%d, img_delta=%#llx)", msg, ok, is_cold_boot, (unsigned long long)img_delta);

    if (a->cb) a->cb(slot, 1, ok, msg, a->user);
    if (a->notify) a->notify(slot, 1, ok, msg);

    // 9. Restore caller's TSD slots & teleport directly into saved caller_ctx!
    pthread_setspecific(g_key18, (void *)(uintptr_t)target_ctx.x18_slot);
    pthread_setspecific(g_keytls, (void *)(uintptr_t)target_ctx.tls_slot);
    pthread_setspecific(g_keytlr, (void *)(uintptr_t)target_ctx.tlr_slot);
    dm_tls_ss_adopt_current((uintptr_t)target_ctx.tls_slot, (uintptr_t)target_ctx.tlr_slot);
    dm_ctx_restore(&target_ctx);
}

static int ss_prepare_slot_for_load(int slot, char *err_out, size_t err_n) {
    pthread_mutex_lock(&g_ss_mu);
    int occ = g_slots[slot].occupied;
    int in_ram = g_slots[slot].live_in_ram;
    int on_disk = g_slots[slot].has_disk_state;
    pthread_mutex_unlock(&g_ss_mu);
    if (!occ) {
        if (err_out) snprintf(err_out, err_n, "Slot is empty");
        return 0;
    }
    if (!in_ram) {
        if (!on_disk) {
            if (err_out) snprintf(err_out, err_n, "Slot is from an older build");
            return 0;
        }
        if (!ss_load_slot_from_disk(slot, err_out, err_n)) return 0;
    }
    return 1;
}

int dm_ss_load_now(int slot) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    char err[128];
    if (!ss_prepare_slot_for_load(slot, err, sizeof err)) return 0;
    pthread_mutex_lock(&g_ss_mu);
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
    dm_stack_call(top, ss_load_on_scratch, &g_load_args);
}

// Optional automated test harness driven by environment variables (off unless set):
//   DM_SS_AUTOSAVE_FRAME=N   trigger save to slot 1 on host present tick N
//   DM_SS_AUTOLOAD_FRAME=M   trigger load from slot 1 on host present tick M
//   DM_SS_EXIT_TICK=K        cleanly exit(0) on host present tick K
static _Atomic uint64_t g_ss_host_ticks;
static void ss_autotest_tick(void) {
    static int inited;
    static uint64_t save_at, load_at, exit_at;
    if (!inited) {
        inited = 1;
        const char *es = getenv("DM_SS_AUTOSAVE_FRAME");
        const char *el = getenv("DM_SS_AUTOLOAD_FRAME");
        const char *ex = getenv("DM_SS_EXIT_TICK");
        save_at = es ? strtoull(es, NULL, 10) : 0;
        load_at = el ? strtoull(el, NULL, 10) : 0;
        exit_at = ex ? strtoull(ex, NULL, 10) : 0;
    }
    if (!save_at && !load_at && !exit_at) return;
    uint64_t t = atomic_fetch_add(&g_ss_host_ticks, 1) + 1;
    if (save_at && t == save_at) {
        LOG("savestate autotest: requesting save slot 1 at host tick %llu", (unsigned long long)t);
        dm_ss_request_save(1, NULL, NULL);
    } else if (load_at && t == load_at) {
        LOG("savestate autotest: requesting load slot 1 at host tick %llu", (unsigned long long)t);
        dm_ss_request_load(1, NULL, NULL);
    } else if (exit_at && t == exit_at) {
        LOG("savestate autotest: PASS reached host tick %llu without crash", (unsigned long long)t);
        _exit(0);
    }
}

// Present-boundary safepoint called from hle_nvn.c (nvnQueuePresentTexture).
__attribute__((no_stack_protector))
void dm_ss_present_safepoint(void) {
    ss_autotest_tick();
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
        char err[128] = "Slot unavailable";
        if (!ss_prepare_slot_for_load(slot, err, sizeof err)) {
            if (cb) cb(slot, 1, 0, err, user);
            if (notify) notify(slot, 1, 0, err);
            return;
        }
        pthread_mutex_lock(&g_ss_mu);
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
