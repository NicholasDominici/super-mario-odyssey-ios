// NVN / Metal GPU state snapshot & VRAM blit restore for Save States (hle_savestate.h).
// Captures GPU-written / render-target / shader-write MTLTexture contents via Metal blit
// encoders into LZ4-compressed memory, restores them cleanly on Load State, and captures
// crisp JPEG thumbnails directly from the most recently presented Metal swapchain texture.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <compression.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "../../host/dm.h"
#include "../../host/hle_savestate.h"
#include "nvn_mtl.h"

extern void own_ss_enum_live_textures_ex(void (*cb)(id<MTLTexture> tex, const void *alias_key_bytes, size_t alias_key_len, uint64_t serial, void *ctx), void *ctx);
extern id<MTLTexture> mtl_ss_ensure_vram_tex(const void *ak_bytes, size_t ak_len, uint64_t serial);
extern int mtl_ss_save_registries(uint8_t **buf_out, size_t *len_out);
extern int mtl_ss_restore_registries(const uint8_t *buf, size_t len, int is_cold_boot);
extern int dm_nvn_hle_ss_save(uint8_t **buf_out, size_t *len_out);
extern int dm_nvn_hle_ss_restore(const uint8_t *buf, size_t len, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta);
extern void mtl_ss_device_and_queue(id<MTLDevice> *dev_out, id<MTLCommandQueue> *q_out);
extern void mtl_ss_invalidate_after_restore(void);
extern void mtl_ss_capture_preload_frame(id<MTLTexture> src, const int crop[4]);
extern void mtl_ss_trigger_load_ripple(void);

// Track the most recently presented swapchain texture for synchronous thumbnail capture.
static pthread_mutex_t g_pres_mu = PTHREAD_MUTEX_INITIALIZER;
static id<MTLTexture> g_last_pres_tex;
static int g_last_pres_crop[4];
static int g_last_pres_has_crop;

void mtl_ss_note_present_tex(id<MTLTexture> tex, const int crop[4]) {
    if (!tex) return;
    pthread_mutex_lock(&g_pres_mu);
    g_last_pres_tex = tex;
    if (crop) {
        memcpy(g_last_pres_crop, crop, sizeof g_last_pres_crop);
        g_last_pres_has_crop = 1;
    } else {
        g_last_pres_has_crop = 0;
    }
    pthread_mutex_unlock(&g_pres_mu);
}

// Pixel format byte-per-pixel lookup for standard color render-target / compute-write formats.
// Returns 0 for compressed, multisample, or depth/stencil formats that require specialized handling.
static size_t pf_bpp(MTLPixelFormat pf) {
    switch (pf) {
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm:
    case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint:
    case MTLPixelFormatA8Unorm:
        return 1;
    case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm:
    case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Snorm:
    case MTLPixelFormatRG8Uint: case MTLPixelFormatRG8Sint:
    case MTLPixelFormatB5G6R5Unorm: case MTLPixelFormatA1BGR5Unorm:
    case MTLPixelFormatABGR4Unorm: case MTLPixelFormatBGR5A1Unorm:
        return 2;
    case MTLPixelFormatR32Uint: case MTLPixelFormatR32Sint: case MTLPixelFormatR32Float:
    case MTLPixelFormatRG16Unorm: case MTLPixelFormatRG16Snorm:
    case MTLPixelFormatRG16Uint: case MTLPixelFormatRG16Sint: case MTLPixelFormatRG16Float:
    case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatRGBA8Snorm: case MTLPixelFormatRGBA8Uint: case MTLPixelFormatRGBA8Sint:
    case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatRGB10A2Uint:
    case MTLPixelFormatRG11B10Float: case MTLPixelFormatRGB9E5Float:
    case MTLPixelFormatBGR10A2Unorm:
        return 4;
    case MTLPixelFormatRG32Uint: case MTLPixelFormatRG32Sint: case MTLPixelFormatRG32Float:
    case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Snorm:
    case MTLPixelFormatRGBA16Uint: case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA16Float:
        return 8;
    case MTLPixelFormatRGBA32Uint: case MTLPixelFormatRGBA32Sint: case MTLPixelFormatRGBA32Float:
        return 16;
    default:
        return 0;
    }
}

#define SS_MAX_ALIAS_KEY 128

typedef struct {
    __strong id<MTLTexture> tex;
    uint8_t alias_key[SS_MAX_ALIAS_KEY];
    uint32_t alias_key_len;
    uint64_t serial;
    NSUInteger width, height, depth, mip_count, slice_count;
    size_t bpp;
    size_t raw_size;
    size_t lz4_size;
    uint8_t *lz4_data;
} ss_gpu_tex_t;

struct dm_ss_gpu {
    uint8_t *hle_meta;
    size_t hle_meta_len;
    uint8_t *mtl_meta;
    size_t mtl_meta_len;
    int n_tex;
    ss_gpu_tex_t *texs;
    uint64_t total_raw;
    uint64_t total_comp;
};

static size_t tex_total_bytes(id<MTLTexture> t, size_t bpp, NSUInteger slices) {
    size_t total = 0;
    NSUInteger w = t.width, h = t.height, d = t.depth;
    for (NSUInteger m = 0; m < t.mipmapLevelCount; m++) {
        NSUInteger mw = w > 0 ? w : 1;
        NSUInteger mh = h > 0 ? h : 1;
        NSUInteger md = d > 0 ? d : 1;
        size_t bpr = ((mw * bpp) + 255) & ~(size_t)255;
        size_t bpi = bpr * mh;
        total += bpi * md * slices;
        w >>= 1; h >>= 1; d >>= 1;
    }
    return total;
}

static NSUInteger tex_slice_count(id<MTLTexture> t) {
    NSUInteger s = t.arrayLength;
    if (t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray) s *= 6;
    return s > 0 ? s : 1;
}

typedef struct {
    __strong id<MTLTexture> tex;
    uint8_t alias_key[SS_MAX_ALIAS_KEY];
    uint32_t alias_key_len;
    uint64_t serial;
} enum_item_t;

typedef struct {
    enum_item_t *items;
    int count;
    int cap;
} enum_ctx_t;

static void collect_gpu_tex_cb(id<MTLTexture> tex, const void *ak_bytes, size_t ak_len, uint64_t serial, void *ctx_) {
    enum_ctx_t *c = (enum_ctx_t *)ctx_;
    if (!tex || tex.parentTexture || tex.buffer) return;   // skip views & buffer-backed (already covered by guest RAM)
    if (tex.storageMode == MTLStorageModeMemoryless) return;
    if (tex.sampleCount > 1) return;                       // MSAA render targets are transient
    // Capture ALL non-memoryless private/shared textures in g_alias (including RenderTarget,
    // ShaderWrite, and CopyTextureToTexture-populated cubemaps/lightmaps whose usage may only be ShaderRead!)
    if (pf_bpp(tex.pixelFormat) == 0) return;
    if (tex.width == 0 || tex.height == 0) return;
    if (ak_len > SS_MAX_ALIAS_KEY) return;
    // Cap individual pathological transient scratch allocations (>64 MiB single texture)
    size_t bytes = tex_total_bytes(tex, pf_bpp(tex.pixelFormat), tex_slice_count(tex));
    if (bytes == 0 || bytes > (64u << 20)) return;
    if (c->count == c->cap) {
        int nc = c->cap ? c->cap * 2 : 64;
        enum_item_t *ni = calloc((size_t)nc, sizeof *ni);
        if (!ni) return;
        for (int i = 0; i < c->count; i++) {
            ni[i] = c->items[i];
            c->items[i].tex = nil;
        }
        free(c->items);
        c->items = ni;
        c->cap = nc;
    }
    enum_item_t *it = &c->items[c->count++];
    it->tex = tex;
    if (ak_bytes && ak_len) memcpy(it->alias_key, ak_bytes, ak_len);
    it->alias_key_len = (uint32_t)ak_len;
    it->serial = serial;
}

void dm_nvn_ss_drain(void) {
    mtl_drain();
}

dm_ss_gpu_t *dm_nvn_ss_capture(uint32_t *tex_count_out, uint64_t *raw_bytes_out, uint64_t *comp_bytes_out) {
    if (tex_count_out) *tex_count_out = 0;
    if (raw_bytes_out) *raw_bytes_out = 0;
    if (comp_bytes_out) *comp_bytes_out = 0;

    @autoreleasepool {
        id<MTLDevice> dev = nil;
        id<MTLCommandQueue> q = nil;
        mtl_ss_device_and_queue(&dev, &q);
        if (!dev || !q) return NULL;

        dm_ss_gpu_t *g = calloc(1, sizeof *g);
        if (!g) return NULL;
        dm_nvn_hle_ss_save(&g->hle_meta, &g->hle_meta_len);
        mtl_ss_save_registries(&g->mtl_meta, &g->mtl_meta_len);

        enum_ctx_t ectx = {0};
        own_ss_enum_live_textures_ex(collect_gpu_tex_cb, &ectx);
        if (ectx.count == 0) {
            free(ectx.items);
            return g;
        }

        g->texs = calloc((size_t)ectx.count, sizeof(ss_gpu_tex_t));
        if (!g->texs) {
            for (int i = 0; i < ectx.count; i++) ectx.items[i].tex = nil;
            free(ectx.items);
            return g;
        }

        size_t max_bytes = 0;
        for (int i = 0; i < ectx.count; i++) {
            id<MTLTexture> t = ectx.items[i].tex;
            size_t b = tex_total_bytes(t, pf_bpp(t.pixelFormat), tex_slice_count(t));
            if (b > max_bytes) max_bytes = b;
        }
        id<MTLBuffer> stage = max_bytes ? [dev newBufferWithLength:max_bytes options:MTLResourceStorageModeShared] : nil;

        if (stage) {
            for (int i = 0; i < ectx.count; i++) {
                id<MTLTexture> t = ectx.items[i].tex;
                size_t bpp = pf_bpp(t.pixelFormat);
                NSUInteger slices = tex_slice_count(t);
                size_t raw_sz = tex_total_bytes(t, bpp, slices);

                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                size_t off = 0;
                NSUInteger w = t.width, h = t.height, d = t.depth;
                for (NSUInteger m = 0; m < t.mipmapLevelCount; m++) {
                    NSUInteger mw = w > 0 ? w : 1;
                    NSUInteger mh = h > 0 ? h : 1;
                    NSUInteger md = d > 0 ? d : 1;
                    size_t bpr = ((mw * bpp) + 255) & ~(size_t)255;
                    size_t bpi = bpr * mh;
                    for (NSUInteger sl = 0; sl < slices; sl++) {
                        [blit copyFromTexture:t
                                  sourceSlice:sl
                                  sourceLevel:m
                                 sourceOrigin:MTLOriginMake(0, 0, 0)
                                   sourceSize:MTLSizeMake(mw, mh, md)
                                     toBuffer:stage
                            destinationOffset:off
                       destinationBytesPerRow:bpr
                     destinationBytesPerImage:bpi];
                        off += bpi * md;
                    }
                    w >>= 1; h >>= 1; d >>= 1;
                }
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                if (cb.status != MTLCommandBufferStatusCompleted) continue;

                size_t dst_cap = raw_sz + (raw_sz / 16) + 4096;
                uint8_t *comp = malloc(dst_cap);
                if (!comp) continue;
                size_t csz = compression_encode_buffer(comp, dst_cap, stage.contents, raw_sz, NULL, COMPRESSION_LZ4);
                if (csz == 0 || csz >= raw_sz) {
                    memcpy(comp, stage.contents, raw_sz);
                    csz = raw_sz;
                }
                uint8_t *shrunk = realloc(comp, csz ? csz : 1);
                if (shrunk) comp = shrunk;

                ss_gpu_tex_t *rec = &g->texs[g->n_tex++];
                rec->tex = t;
                memcpy(rec->alias_key, ectx.items[i].alias_key, ectx.items[i].alias_key_len);
                rec->alias_key_len = ectx.items[i].alias_key_len;
                rec->serial = ectx.items[i].serial;
                rec->width = t.width;
                rec->height = t.height;
                rec->depth = t.depth;
                rec->mip_count = t.mipmapLevelCount;
                rec->slice_count = slices;
                rec->bpp = bpp;
                rec->raw_size = raw_sz;
                rec->lz4_size = csz;
                rec->lz4_data = comp;
                g->total_raw += raw_sz;
                g->total_comp += csz;
            }
        }

        for (int i = 0; i < ectx.count; i++) ectx.items[i].tex = nil;
        free(ectx.items);

        if (tex_count_out) *tex_count_out = (uint32_t)g->n_tex;
        if (raw_bytes_out) *raw_bytes_out = g->total_raw;
        if (comp_bytes_out) *comp_bytes_out = g->total_comp;
        return g;
    }
}

int dm_nvn_ss_restore(const dm_ss_gpu_t *g, int is_cold_boot, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta) {
    // Snapshot the currently displayed frame before restoring GPU state so the present shader
    // can ripple-refract smoothly from the pre-load screen into the restored state.
    {
        pthread_mutex_lock(&g_pres_mu);
        id<MTLTexture> prev_tex = g_last_pres_tex;
        int has_crop = g_last_pres_has_crop;
        int prev_crop[4];
        memcpy(prev_crop, g_last_pres_crop, sizeof prev_crop);
        pthread_mutex_unlock(&g_pres_mu);
        if (prev_tex) mtl_ss_capture_preload_frame(prev_tex, has_crop ? prev_crop : NULL);
    }
    if (!g) { mtl_ss_invalidate_after_restore(); mtl_ss_trigger_load_ripple(); return 1; }
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        id<MTLCommandQueue> q = nil;
        mtl_ss_device_and_queue(&dev, &q);
        if (!dev || !q) return 0;

        // 1. Restore NVN HLE + Metal registries (pools, texture/sampler registrations, dpool bases, prog keys)
        if (g->hle_meta && g->hle_meta_len) {
            dm_nvn_hle_ss_restore(g->hle_meta, g->hle_meta_len, saved_img_lo, saved_img_hi, img_delta);
        }
        if (g->mtl_meta && g->mtl_meta_len) {
            mtl_ss_restore_registries(g->mtl_meta, g->mtl_meta_len, is_cold_boot);
        }

        // 2. Restore GPU-writable VRAM textures (recreating missing MTLTextures on cold boot via alias_key!)
        size_t max_bytes = 0;
        for (int i = 0; i < g->n_tex; i++) if (g->texs[i].raw_size > max_bytes) max_bytes = g->texs[i].raw_size;
        if (max_bytes > 0) {
            id<MTLBuffer> stage = [dev newBufferWithLength:max_bytes options:MTLResourceStorageModeShared];
            if (!stage) return 0;

            for (int i = 0; i < g->n_tex; i++) {
                const ss_gpu_tex_t *rec = &g->texs[i];
                if (!rec->lz4_data) continue;
                // Always resolve/re-register through g_alias & g_by_serial (even on same-session loads!)
                // so scene transitions (e.g. interior -> exterior) never blit into an evicted orphan MTLTexture.
                id<MTLTexture> target = rec->alias_key_len ? mtl_ss_ensure_vram_tex(rec->alias_key, rec->alias_key_len, rec->serial) : (!is_cold_boot ? rec->tex : nil);
                if (!target) continue;
                if (target.width != rec->width || target.height != rec->height || target.depth != rec->depth ||
                    target.mipmapLevelCount != rec->mip_count || tex_slice_count(target) != rec->slice_count) {
                    continue;
                }
                if (rec->lz4_size == rec->raw_size) {
                    memcpy(stage.contents, rec->lz4_data, rec->raw_size);
                } else {
                    size_t dec = compression_decode_buffer(stage.contents, rec->raw_size, rec->lz4_data, rec->lz4_size, NULL, COMPRESSION_LZ4);
                    if (dec != rec->raw_size) continue;
                }

                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                size_t off = 0;
                NSUInteger w = rec->width, h = rec->height, d = rec->depth;
                for (NSUInteger m = 0; m < rec->mip_count; m++) {
                    NSUInteger mw = w > 0 ? w : 1;
                    NSUInteger mh = h > 0 ? h : 1;
                    NSUInteger md = d > 0 ? d : 1;
                    size_t bpr = ((mw * rec->bpp) + 255) & ~(size_t)255;
                    size_t bpi = bpr * mh;
                    for (NSUInteger sl = 0; sl < rec->slice_count; sl++) {
                        [blit copyFromBuffer:stage
                                sourceOffset:off
                           sourceBytesPerRow:bpr
                         sourceBytesPerImage:bpi
                                  sourceSize:MTLSizeMake(mw, mh, md)
                                   toTexture:target
                            destinationSlice:sl
                            destinationLevel:m
                           destinationOrigin:MTLOriginMake(0, 0, 0)];
                        off += bpi * md;
                    }
                    w >>= 1; h >>= 1; d >>= 1;
                }
                [blit endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
            }
        }
        mtl_ss_invalidate_after_restore();
        mtl_ss_trigger_load_ripple();
        return 1;
    }
}

typedef struct {
    uint64_t hle_meta_len;
    uint64_t mtl_meta_len;
    uint64_t total_raw;
    uint64_t total_comp;
    uint32_t n_tex;
    uint32_t _pad;
} ss_gpu_disk_hdr_t;

typedef struct {
    uint8_t alias_key[SS_MAX_ALIAS_KEY];
    uint32_t alias_key_len;
    uint32_t _pad;
    uint64_t serial;
    uint64_t width, height, depth, mip_count, slice_count;
    uint64_t bpp, raw_size, lz4_size;
} ss_gpu_tex_disk_t;

int dm_nvn_ss_serialize(const dm_ss_gpu_t *g, uint8_t **out_buf, size_t *out_len) {
    if (out_buf) *out_buf = NULL;
    if (out_len) *out_len = 0;
    if (!g) return 1;

    size_t tot = sizeof(ss_gpu_disk_hdr_t) + g->hle_meta_len + g->mtl_meta_len;
    for (int i = 0; i < g->n_tex; i++) tot += sizeof(ss_gpu_tex_disk_t) + g->texs[i].lz4_size;

    uint8_t *buf = malloc(tot);
    if (!buf) return 0;
    ss_gpu_disk_hdr_t hdr = {
        .hle_meta_len = g->hle_meta_len,
        .mtl_meta_len = g->mtl_meta_len,
        .total_raw = g->total_raw,
        .total_comp = g->total_comp,
        .n_tex = (uint32_t)g->n_tex,
    };
    size_t off = 0;
    memcpy(buf + off, &hdr, sizeof hdr); off += sizeof hdr;
    if (g->hle_meta_len && g->hle_meta) { memcpy(buf + off, g->hle_meta, g->hle_meta_len); off += g->hle_meta_len; }
    if (g->mtl_meta_len && g->mtl_meta) { memcpy(buf + off, g->mtl_meta, g->mtl_meta_len); off += g->mtl_meta_len; }
    for (int i = 0; i < g->n_tex; i++) {
        const ss_gpu_tex_t *r = &g->texs[i];
        ss_gpu_tex_disk_t td;
        memset(&td, 0, sizeof td);
        memcpy(td.alias_key, r->alias_key, r->alias_key_len <= SS_MAX_ALIAS_KEY ? r->alias_key_len : SS_MAX_ALIAS_KEY);
        td.alias_key_len = r->alias_key_len;
        td.serial = r->serial;
        td.width = r->width; td.height = r->height; td.depth = r->depth;
        td.mip_count = r->mip_count; td.slice_count = r->slice_count;
        td.bpp = r->bpp; td.raw_size = r->raw_size; td.lz4_size = r->lz4_size;
        memcpy(buf + off, &td, sizeof td); off += sizeof td;
        if (r->lz4_size && r->lz4_data) { memcpy(buf + off, r->lz4_data, r->lz4_size); off += r->lz4_size; }
    }
    *out_buf = buf; *out_len = off;
    return 1;
}

dm_ss_gpu_t *dm_nvn_ss_deserialize(const uint8_t *buf, size_t len) {
    if (!buf || len < sizeof(ss_gpu_disk_hdr_t)) return NULL;
    ss_gpu_disk_hdr_t hdr;
    memcpy(&hdr, buf, sizeof hdr);
    size_t off = sizeof hdr;
    if (hdr.hle_meta_len > len - off) return NULL;
    dm_ss_gpu_t *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    if (hdr.hle_meta_len) {
        g->hle_meta = malloc(hdr.hle_meta_len);
        if (!g->hle_meta) { dm_nvn_ss_free(g); return NULL; }
        memcpy(g->hle_meta, buf + off, hdr.hle_meta_len);
        g->hle_meta_len = hdr.hle_meta_len;
        off += hdr.hle_meta_len;
    }
    if (hdr.mtl_meta_len > len - off) { dm_nvn_ss_free(g); return NULL; }
    if (hdr.mtl_meta_len) {
        g->mtl_meta = malloc(hdr.mtl_meta_len);
        if (!g->mtl_meta) { dm_nvn_ss_free(g); return NULL; }
        memcpy(g->mtl_meta, buf + off, hdr.mtl_meta_len);
        g->mtl_meta_len = hdr.mtl_meta_len;
        off += hdr.mtl_meta_len;
    }
    g->total_raw = hdr.total_raw;
    g->total_comp = hdr.total_comp;
    if (hdr.n_tex) {
        g->texs = calloc(hdr.n_tex, sizeof(ss_gpu_tex_t));
        if (!g->texs) { dm_nvn_ss_free(g); return NULL; }
        for (uint32_t i = 0; i < hdr.n_tex; i++) {
            if (sizeof(ss_gpu_tex_disk_t) > len - off) { dm_nvn_ss_free(g); return NULL; }
            ss_gpu_tex_disk_t td;
            memcpy(&td, buf + off, sizeof td); off += sizeof td;
            if (td.lz4_size > len - off) { dm_nvn_ss_free(g); return NULL; }
            ss_gpu_tex_t *r = &g->texs[g->n_tex++];
            memcpy(r->alias_key, td.alias_key, sizeof r->alias_key);
            r->alias_key_len = td.alias_key_len;
            r->serial = td.serial;
            r->width = (NSUInteger)td.width; r->height = (NSUInteger)td.height; r->depth = (NSUInteger)td.depth;
            r->mip_count = (NSUInteger)td.mip_count; r->slice_count = (NSUInteger)td.slice_count;
            r->bpp = (size_t)td.bpp; r->raw_size = (size_t)td.raw_size; r->lz4_size = (size_t)td.lz4_size;
            if (r->lz4_size) {
                r->lz4_data = malloc(r->lz4_size);
                if (!r->lz4_data) { dm_nvn_ss_free(g); return NULL; }
                memcpy(r->lz4_data, buf + off, r->lz4_size);
                off += r->lz4_size;
            }
        }
    }
    return g;
}

void dm_nvn_ss_free(dm_ss_gpu_t *g) {
    if (!g) return;
    free(g->hle_meta);
    free(g->mtl_meta);
    for (int i = 0; i < g->n_tex; i++) {
        g->texs[i].tex = nil;
        free(g->texs[i].lz4_data);
    }
    free(g->texs);
    free(g);
}

// Synchronously capture the most recently presented frame as a crisp JPEG thumbnail (~640px wide).
int dm_nvn_ss_capture_thumb(const char *path_jpg) {
    if (!path_jpg || !*path_jpg) return 0;
    @autoreleasepool {
        id<MTLDevice> dev = nil;
        id<MTLCommandQueue> q = nil;
        mtl_ss_device_and_queue(&dev, &q);
        if (!dev || !q) return 0;

        pthread_mutex_lock(&g_pres_mu);
        id<MTLTexture> src = g_last_pres_tex;
        int has_crop = g_last_pres_has_crop;
        int crop[4]; memcpy(crop, g_last_pres_crop, sizeof crop);
        pthread_mutex_unlock(&g_pres_mu);
        if (!src || src.width == 0 || src.height == 0) return 0;

        size_t bpp = pf_bpp(src.pixelFormat);
        if (bpp != 4) return 0;   // RGBA8 / BGRA8 / RGB10A2

        NSUInteger cx = 0, cy = 0, cw = src.width, ch = src.height;
        if (has_crop && crop[2] > 0 && crop[3] > 0 &&
            (NSUInteger)(crop[0] + crop[2]) <= src.width &&
            (NSUInteger)(crop[1] + crop[3]) <= src.height) {
            cx = (NSUInteger)crop[0]; cy = (NSUInteger)crop[1];
            cw = (NSUInteger)crop[2]; ch = (NSUInteger)crop[3];
        }

        size_t bpr = ((cw * 4) + 255) & ~(size_t)255;
        id<MTLBuffer> buf = [dev newBufferWithLength:bpr * ch options:MTLResourceStorageModeShared];
        if (!buf) return 0;

        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(cx, cy, 0)
                   sourceSize:MTLSizeMake(cw, ch, 1)
                     toBuffer:buf
            destinationOffset:0
       destinationBytesPerRow:bpr
     destinationBytesPerImage:bpr * ch];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) return 0;

        BOOL is_bgra = (src.pixelFormat == MTLPixelFormatBGRA8Unorm || src.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB);
        CGBitmapInfo bmi = is_bgra
            ? (kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst)
            : (kCGBitmapByteOrder32Big | kCGImageAlphaNoneSkipLast);

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, buf.contents, bpr * ch, NULL);
        CGImageRef full = CGImageCreate(cw, ch, 8, 32, bpr, cs, bmi, prov, NULL, true, kCGRenderingIntentDefault);
        CGDataProviderRelease(prov);
        if (!full) { CGColorSpaceRelease(cs); return 0; }

        // Downscale neatly to max 640px wide so gallery cards stay sharp and lightweight (~30-60 KB)
        size_t tw = cw > 640 ? 640 : cw;
        size_t th = (size_t)((double)ch * ((double)tw / (double)cw) + 0.5);
        if (th < 1) th = 1;
        CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (!ctx) { CGImageRelease(full); return 0; }
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(0, 0, tw, th), full);
        CGImageRef thumb = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        CGImageRelease(full);
        if (!thumb) return 0;

        NSURL *url = [NSURL fileURLWithPath:@(path_jpg)];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
        int ok = 0;
        if (dest) {
            NSDictionary *opts = @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.86 };
            CGImageDestinationAddImage(dest, thumb, (__bridge CFDictionaryRef)opts);
            ok = CGImageDestinationFinalize(dest) ? 1 : 0;
            CFRelease(dest);
        }
        CGImageRelease(thumb);
        return ok;
    }
}
