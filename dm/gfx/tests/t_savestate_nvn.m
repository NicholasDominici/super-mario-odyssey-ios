// Native Apple Silicon Metal GPU test for Save State VRAM capture/restore + JPEG thumbnail capture.
// Verifies pixel-exact restoration of GPU-private MTLTexture render targets (RGBA8Unorm)
// through nvn_savestate.m's LZ4 blit pipeline and crisp JPEG thumbnail generation.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <ImageIO/ImageIO.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "../../host/hle_savestate.h"

// Minimal stubs satisfying nvn_savestate.m's extern hooks
static id<MTLDevice> g_tdev;
static id<MTLCommandQueue> g_tq;
static NSMutableArray<id<MTLTexture>> *g_live_texs;
static int g_invalidated;

void mtl_drain(void) {}
void mtl_ss_device_and_queue(id<MTLDevice> *dev_out, id<MTLCommandQueue> *q_out) {
    if (dev_out) *dev_out = g_tdev;
    if (q_out) *q_out = g_tq;
}
void mtl_ss_invalidate_after_restore(void) { g_invalidated++; }
void own_ss_enum_live_textures(void (*cb)(id<MTLTexture> tex, void *ctx), void *ctx) {
    for (id<MTLTexture> t in g_live_texs) cb(t, ctx);
}
extern void mtl_ss_note_present_tex(id<MTLTexture> tex, const int crop[4]);

static void upload_rgba8(id<MTLTexture> tex, const uint8_t *px, NSUInteger w, NSUInteger h) {
    size_t bpr = ((w * 4) + 255) & ~(size_t)255;
    id<MTLBuffer> s = [g_tdev newBufferWithLength:bpr * h options:MTLResourceStorageModeShared];
    for (NSUInteger y = 0; y < h; y++) memcpy((uint8_t *)s.contents + y * bpr, px + y * w * 4, w * 4);
    id<MTLCommandBuffer> cb = [g_tq commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromBuffer:s sourceOffset:0 sourceBytesPerRow:bpr sourceBytesPerImage:bpr * h
           sourceSize:MTLSizeMake(w, h, 1) toTexture:tex destinationSlice:0 destinationLevel:0
    destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
}

static void readback_rgba8(id<MTLTexture> tex, uint8_t *out, NSUInteger w, NSUInteger h) {
    size_t bpr = ((w * 4) + 255) & ~(size_t)255;
    id<MTLBuffer> s = [g_tdev newBufferWithLength:bpr * h options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [g_tq commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(w, h, 1) toBuffer:s destinationOffset:0
    destinationBytesPerRow:bpr destinationBytesPerImage:bpr * h];
    [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
    for (NSUInteger y = 0; y < h; y++) memcpy(out + y * w * 4, (uint8_t *)s.contents + y * bpr, w * 4);
}

int main(void) {
    @autoreleasepool {
        g_tdev = MTLCreateSystemDefaultDevice();
        assert(g_tdev != nil);
        g_tq = [g_tdev newCommandQueue];
        assert(g_tq != nil);
        g_live_texs = [NSMutableArray array];

        // 1. Create a GPU-private render target texture (256x256 RGBA8Unorm)
        const NSUInteger W = 256, H = 256;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> rt = [g_tdev newTextureWithDescriptor:td];
        assert(rt != nil);
        [g_live_texs addObject:rt];

        // Fill Pattern A
        uint8_t *patA = malloc(W * H * 4);
        uint8_t *patB = malloc(W * H * 4);
        uint8_t *read = malloc(W * H * 4);
        for (NSUInteger y = 0; y < H; y++) {
            for (NSUInteger x = 0; x < W; x++) {
                size_t i = (y * W + x) * 4;
                patA[i+0] = (uint8_t)((x ^ y) & 0xFF);
                patA[i+1] = (uint8_t)((y * 2) & 0xFF);
                patA[i+2] = 0x33;
                patA[i+3] = 0xFF;
                patB[i+0] = 0x11; patB[i+1] = 0x22; patB[i+2] = 0xEE; patB[i+3] = 0xFF;
            }
        }
        upload_rgba8(rt, patA, W, H);
        mtl_ss_note_present_tex(rt, NULL);

        // 2. Capture GPU VRAM snapshot + JPEG thumbnail
        uint32_t tcnt = 0; uint64_t rawb = 0, compb = 0;
        dm_ss_gpu_t *snap = dm_nvn_ss_capture(&tcnt, &rawb, &compb);
        assert(snap != NULL);
        assert(tcnt == 1);
        assert(rawb >= W * H * 4);
        assert(compb > 0 && compb <= rawb);

        char jpg[256];
        snprintf(jpg, sizeof jpg, "/tmp/t_savestate_nvn_%d.jpg", (int)getpid());
        assert(dm_nvn_ss_capture_thumb(jpg) == 1);
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(jpg)], NULL);
        assert(src != NULL);
        CGImageRef cg = CGImageSourceCreateImageAtIndex(src, 0, NULL);
        assert(cg != NULL && CGImageGetWidth(cg) == W && CGImageGetHeight(cg) == H);
        CGImageRelease(cg); CFRelease(src); unlink(jpg);

        // 3. Corrupt VRAM with Pattern B and verify it changed on GPU
        upload_rgba8(rt, patB, W, H);
        readback_rgba8(rt, read, W, H);
        assert(memcmp(read, patB, W * H * 4) == 0);
        assert(memcmp(read, patA, W * H * 4) != 0);

        // 4. Restore GPU VRAM snapshot and verify 100% pixel-exact match to Pattern A!
        g_invalidated = 0;
        assert(dm_nvn_ss_restore(snap) == 1);
        assert(g_invalidated == 1);
        readback_rgba8(rt, read, W, H);
        assert(memcmp(read, patA, W * H * 4) == 0);

        dm_nvn_ss_free(snap);
        free(patA); free(patB); free(read);
        printf("PASS: t_savestate_nvn (Metal private VRAM blit LZ4 snapshot %llu -> %llu bytes, 100%% pixel-exact restore, JPEG thumbnail)\n",
               (unsigned long long)rawb, (unsigned long long)compb);
        return 0;
    }
}
