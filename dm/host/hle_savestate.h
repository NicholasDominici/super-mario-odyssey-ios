// Native Save States ("Suspend Points") for nxnative / super-mario-odyssey-ios.
// Captures and restores live ARM64 guest threads, guest memory (LZ4-compressed
// resident-page diff, restored in-place to keep zero-copy Metal pools coherent),
// Horizon kernel objects/clock, NVN/Metal GPU state & VRAM render targets,
// APFS-cloned save data, and crisp screenshot thumbnails.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define DM_SS_MAX_SLOTS 8         // Slots 1..8 visible in the floating gallery; slot 0 = Quick Save
#define DM_SS_QUICK_SLOT 0

// Exact ARM64 user-space register context shared with entry.S (_dm_ctx_capture / _dm_ctx_restore).
// Offsets are verified by _Static_assert below and match entry.S verbatim.
typedef struct __attribute__((aligned(16))) dm_cpu_ctx {
    uint64_t x[31];               // +0x000: x0..x30 (x18 holds guest K18 slot value, never loaded into HW x18)
    uint64_t sp;                  // +0x0F8
    uint64_t pc;                  // +0x100
    uint32_t cpsr;                // +0x108 (NZCV flags in bits 31..28)
    uint32_t fpcr;                // +0x10C
    uint32_t fpsr;                // +0x110
    uint32_t _pad;                // +0x114
    uint64_t x18_slot;            // +0x118 (g_key18)
    uint64_t tls_slot;            // +0x120 (g_keytls / tpidr_el0)
    uint64_t tlr_slot;            // +0x128 (g_keytlr / tpidrro_el0)
    __uint128_t v[32];            // +0x130: q0..q31 (512 bytes -> ends at +0x330)
} dm_cpu_ctx_t;

_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, x) == 0x000, "dm_cpu_ctx x offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, sp) == 0x0F8, "dm_cpu_ctx sp offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, pc) == 0x100, "dm_cpu_ctx pc offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, cpsr) == 0x108, "dm_cpu_ctx cpsr offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, fpcr) == 0x10C, "dm_cpu_ctx fpcr offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, fpsr) == 0x110, "dm_cpu_ctx fpsr offset");
_Static_assert(__builtin_offsetof(dm_cpu_ctx_t, v) == 0x130, "dm_cpu_ctx v offset");
_Static_assert(sizeof(dm_cpu_ctx_t) == 0x330, "dm_cpu_ctx size");

// Assembly primitives in entry.S (pure userspace ARM64, no JIT required on iOS or macOS).
int dm_ctx_capture(dm_cpu_ctx_t *ctx);                            // returns 0 on initial capture, 1 when resumed via dm_ctx_restore
__attribute__((noreturn)) void dm_ctx_restore(const dm_cpu_ctx_t *ctx);
__attribute__((noreturn)) void dm_stack_call(void *stack_top, void (*fn)(void *), void *arg);

// Slot metadata returned to UI layers (iOS UIKit / macOS AppKit).
typedef struct dm_ss_slot_info {
    int slot;                     // 0 = Quick Save, 1..DM_SS_MAX_SLOTS = gallery slots
    int occupied;                 // 1 if a snapshot exists on disk or in session cache
    int live_session;             // 1 if instant full-state resume is live in this session
    uint64_t timestamp_unix;      // UTC unix seconds when saved
    uint64_t guest_ns;            // Guest monotonic time (ns) at capture
    uint64_t frame_count;         // Presented frame number at capture
    uint64_t compressed_bytes;    // Snapshot payload size (bytes)
    uint64_t raw_bytes;           // Uncompressed guest RAM + GPU bytes captured
    uint32_t thread_count;        // Live guest threads captured
    uint32_t gpu_tex_count;       // GPU-dirty Metal textures captured
    char thumb_path[1024];        // Absolute path to JPEG/PPM screenshot thumbnail (empty if none)
    char title[128];              // Game title
    char label[128];              // Optional short label
} dm_ss_slot_info_t;

// Completion callback delivered on an unspecified thread (UI dispatches to main queue).
// ok = 1 on success, 0 on failure; msg holds a short human-readable status message.
typedef void (*dm_ss_cb_t)(int slot, int is_load, int ok, const char *msg, void *user);

// Initialize save state storage directory (Documents/savestates/<title_id> or DM_SAVESTATE_DIR).
void dm_ss_init(const char *dir, const char *title_id, const char *game_title);

// Asynchronous UI triggers (safe from UI main thread or hotkeys).
// Executed cleanly at the very next nvnQueuePresentTexture boundary.
int dm_ss_request_save(int slot, dm_ss_cb_t cb, void *user);
int dm_ss_request_load(int slot, dm_ss_cb_t cb, void *user);
int dm_ss_delete_slot(int slot);

// Query slot metadata (for floating screenshot gallery UI).
int dm_ss_get_slot_info(int slot, dm_ss_slot_info_t *out);
int dm_ss_list_slots(dm_ss_slot_info_t *out, int max_slots);      // fills slots 0..max_slots-1
int dm_ss_find_next_empty_slot(void);                             // returns 1..DM_SS_MAX_SLOTS, or 1 if all full
int dm_ss_last_slot(void);                                        // most recently saved slot (or 1)

// Present-boundary safepoint called by hle_nvn.c (nvnQueuePresentTexture) and tests.
void dm_ss_present_safepoint(void);

// Direct synchronous capture/restore (for unit tests & headless testing; caller must be on a guest thread).
int dm_ss_save_now(int slot, const uint8_t *rgba_thumb, int thumb_w, int thumb_h);
int dm_ss_load_now(int slot);

// Notification hook registered by front ends to refresh UI or show toasts on hotkey save/load.
typedef void (*dm_ss_notify_fn)(int slot, int is_load, int ok, const char *msg);
void dm_ss_set_notify(dm_ss_notify_fn fn);

// Gamepad navigation & controller shortcut hooks (ZL + ZR + Minus toggles the strip)
void dm_ss_input_hold(int on);
void dm_ss_input_peek(uint64_t *buttons, int32_t axes[4]);
void dm_ss_register_toggle_cb(void (*cb)(void));
void dm_ss_check_pad_shortcut(uint64_t raw_buttons);

// ---- Internal subsystem hooks ----
// Clock (hle_os.c)
void dm_clock_ss_save(uint64_t *guest_ns_out, uint64_t *frame_out);
void dm_clock_ss_restore(uint64_t saved_guest_ns, uint64_t saved_frame);

// Guest memory regions & SVC mapping state (hle_svc.c)
typedef struct dm_ss_mem_span {
    uintptr_t base;
    size_t size;
    uint32_t kind;                // 1=mod_data, 2=heap, 3=stack, 4=alias
} dm_ss_mem_span_t;

typedef struct dm_ss_svc_state {
    size_t heap_cur;
    size_t heap_seen;
    uint64_t alias_hw;
    int64_t alias_mapped;
    uint32_t nmap;
    uint32_t alias_words;
    uint32_t exposed_words;
    void *maps_copy;              // malloc'd copy of g_map[0..nmap-1]
    size_t maps_bytes;
    uint64_t *alias_bits_copy;
    uint64_t *alias_exposed_copy;
} dm_ss_svc_state_t;

int dm_svc_ss_enum_spans(dm_ss_mem_span_t *out, int max_spans);
int dm_svc_ss_save(dm_ss_svc_state_t *out);
int dm_svc_ss_restore(const dm_ss_svc_state_t *st);
void dm_svc_ss_free(dm_ss_svc_state_t *st);
uintptr_t dm_svc_as_base(void);
size_t dm_svc_as_size(void);

// Host bigstack helpers (hle_bigstack.c)
uintptr_t dm_bigstack_current_top(void);
uintptr_t dm_bigstack_ensure(void);

// Thread & Horizon kernel handle snapshot/restore (hle_thread.c)
enum {
    DM_SS_THR_GUEST = 0,          // stopped in guest code via SIGUSR2 (full ucontext)
    DM_SS_THR_SVC_LEAVE = 1,      // stopped exiting an SVC (svc_regs frame)
    DM_SS_THR_SVC_WAIT = 2,       // blocked inside Horizon SVC wait (wkind 1..4 or sleep)
    DM_SS_THR_CALLER = 3,         // the calling thread itself (restored via caller_ctx)
    DM_SS_THR_UNSTARTED = 4,      // created via CreateThread, StartThread not yet called
    DM_SS_THR_EXITED = 5,         // already exited via ExitThread, handle still open for WaitThread/CloseHandle
};

typedef struct dm_ss_thr_snap {
    uint32_t handle;
    uint64_t id;
    uint64_t entry, arg, stack_top;
    int prio, core;
    uint64_t mask;
    int started, entered, exited, closed, cancel, host_owned;
    int mode;                     // DM_SS_THR_*
    int wkind;
    uint64_t waddr, wkey;
    uint32_t wtag;
    uint32_t w_handles[64];       // for wkind == 4 (WaitSynchronization)
    int wn;
    int64_t rem_timeout_ns;       // <0 infinite, >=0 remaining ns at snapshot time
    int last_svc;
    uint64_t svc_pc;
    uint64_t svc_regs[100];       // 800-byte entry.S gate frame when mode == SVC_WAIT / SVC_LEAVE
    int has_svc_regs;
    dm_cpu_ctx_t ctx;
} dm_ss_thr_snap_t;

typedef struct dm_ss_evt_snap {
    uint32_t handle_w;            // write handle (0 if closed)
    uint32_t handle_r;            // read handle (0 if closed)
    int signaled;
    int refs;
    void *se_guest_obj;           // bound SystemEvent guest pointer (NULL if unbound)
    uint64_t se_binding_id;
} dm_ss_evt_snap_t;

typedef struct dm_ss_world {
    uint64_t next_id;
    uint64_t next_se_id;
    uint32_t caller_handle;
    int n_threads;
    dm_ss_thr_snap_t *threads;
    int n_events;
    dm_ss_evt_snap_t *events;
} dm_ss_world_t;

int dm_thr_ss_stop_world(dm_ss_world_t *out);
int dm_thr_ss_restore_world(const dm_ss_world_t *snap, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta);
void dm_thr_ss_resume_world(void);
void dm_thr_ss_free_world(dm_ss_world_t *w);

// Filesystem save-dir APFS snapshot/restore & mount/fd state (hle_fs.c)
int dm_fs_ss_save(const char *slot_dir);
int dm_fs_ss_restore(const char *slot_dir);
int dm_fs_ss_save_state(uint8_t **buf_out, size_t *len_out);
int dm_fs_ss_restore_mounts(const uint8_t *buf, size_t len);
int dm_fs_ss_restore_fds(const uint8_t *buf, size_t len);

// Audio / AudioRenderer / VI vsync hooks (weak defaults in hle_savestate.c for minimal tests)
void dm_audio_ss_pause(int on);
int dm_audio_ss_save(uint8_t **buf_out, size_t *len_out);
int dm_audio_ss_restore(const uint8_t *buf, size_t len);
void dm_audren_ss_pause(int on);
void dm_audren_ss_save(uint64_t *h0, uint64_t *h1, int *open_out);
void dm_audren_ss_restore(uint64_t h0, uint64_t h1, int was_open);
uint64_t dm_vi_ss_get_vsync(void);
void dm_vi_ss_set_vsync(uint64_t ev);

// NVN / Metal GPU state snapshot/restore (nvn_savestate.m; weak no-ops in host-only unit tests)
typedef struct dm_ss_gpu dm_ss_gpu_t;
void dm_nvn_ss_drain(void);
dm_ss_gpu_t *dm_nvn_ss_capture(uint32_t *tex_count_out, uint64_t *raw_bytes_out, uint64_t *comp_bytes_out);
int dm_nvn_ss_restore(const dm_ss_gpu_t *gpu, int is_cold_boot, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta);
int dm_nvn_ss_serialize(const dm_ss_gpu_t *gpu, uint8_t **out_buf, size_t *out_len);
dm_ss_gpu_t *dm_nvn_ss_deserialize(const uint8_t *buf, size_t len);
void dm_nvn_ss_free(dm_ss_gpu_t *gpu);
int dm_nvn_ss_capture_thumb(const char *path_jpg);

// Test helper: drop in-RAM cache for a slot so the next load exercises cold-boot disk reload from state.bin
void dm_ss_evict_ram_for_test(int slot);

#ifdef __cplusplus
}
#endif
