#import "ObeliskHost.h"
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/CATransaction.h>
#include <assert.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond)                                                                                \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);                        \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

static id<MTLTexture> makeSharedReadbackTexture(id<MTLDevice> device, uint32_t w, uint32_t h) {
    MTLTextureDescriptor *desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:w
                                                          height:h
                                                       mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    return [device newTextureWithDescriptor:desc];
}

static void fillTextureColor(id<MTLCommandQueue> queue, id<MTLTexture> tex,
                             double r, double g, double b, double a) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = tex;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, a);
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
}

static void readCenterPixelBGRA(id<MTLCommandQueue> queue, id<MTLTexture> privateOrSharedTex,
                                uint8_t outBGRA[4]) {
    id<MTLDevice> dev = privateOrSharedTex.device;
    id<MTLTexture> staging = privateOrSharedTex;
    if (privateOrSharedTex.storageMode == MTLStorageModePrivate) {
        staging = makeSharedReadbackTexture(dev, (uint32_t)privateOrSharedTex.width,
                                            (uint32_t)privateOrSharedTex.height);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:privateOrSharedTex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(privateOrSharedTex.width, privateOrSharedTex.height, 1)
                    toTexture:staging
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    NSUInteger cx = staging.width / 2;
    NSUInteger cy = staging.height / 2;
    [staging getBytes:outBGRA
          bytesPerRow:4
           fromRegion:MTLRegionMake2D(cx, cy, 1, 1)
          mipmapLevel:0];
}

static int test_unified_queue_and_c_abi(void) {
    ObeliskHostRef cHost = obelisk_host_create();
    CHECK(cHost != NULL);
    CHECK(obelisk_host_device_raw(cHost) != NULL);
    CHECK(obelisk_host_command_queue_raw(cHost) != NULL);
    CHECK(obelisk_host_shared_event_raw(cHost) != NULL);

    uint64_t s1 = obelisk_host_next_signal_value(cHost);
    uint64_t s2 = obelisk_host_next_signal_value(cHost);
    CHECK(s1 == 1);
    CHECK(s2 == 2);

    ObeliskSurfaceRef backbuf = obelisk_host_create_private_backbuffer(
        cHost, 320, 180, (uint32_t)MTLPixelFormatBGRA8Unorm);
    CHECK(backbuf != NULL);
    CHECK(obelisk_surface_is_zero_copy_private(backbuf));
    CHECK(obelisk_surface_width(backbuf) == 320);
    CHECK(obelisk_surface_height(backbuf) == 180);
    CHECK(obelisk_surface_texture_raw(backbuf) != NULL);
    obelisk_surface_release(backbuf);

    obelisk_host_wait_idle(cHost);
    obelisk_host_destroy(cHost);
    printf("[PASS] test_unified_queue_and_c_abi\n");
    return 0;
}

static int test_layer_config_and_immediate_vs_coalesced_present(void) {
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.drawableSize = CGSizeMake(256, 256);
        [host attachMetalLayer:layer];
        CHECK(layer.device == host.device);
        CHECK(layer.maximumDrawableCount == 2);
        CHECK(layer.opaque == YES);
        CHECK(layer.framebufferOnly == YES);

        ObeliskImportedSurface *surf =
            [host createPrivateBackbufferWithWidth:256 height:256 pixelFormat:MTLPixelFormatBGRA8Unorm];
        CHECK(surf != nil);
        fillTextureColor(host.commandQueue, surf.texture, 1.0, 0.0, 0.0, 1.0);

        // Idle present: commits immediately without waiting for DisplayLink.
        ObeliskPresentResult r1;
        CHECK([host presentSurface:surf toLayer:layer deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&r1]);
        CHECK(r1.succeeded);
        CHECK(r1.presentedImmediately);
        CHECK(r1.usedDirectScanout);

        // Wait idle, then deterministically hold the next present in-flight via sharedEvent wait
        // so the subsequent present coalesces onto the DisplayLink pending slot.
        [host waitUntilIdle];

        uint64_t gateVal = [host nextSignalValue];
        ObeliskPresentResult rBusy1;
        CHECK([host presentSurface:surf
                           toLayer:layer
                  deltaTimeSeconds:1.0 / 60.0
                    waitEventValue:gateVal
                            result:&rBusy1]);
        CHECK(rBusy1.succeeded);
        CHECK(rBusy1.presentedImmediately);

        ObeliskPresentResult rBusy2;
        CHECK([host presentSurface:surf
                           toLayer:layer
                  deltaTimeSeconds:1.0 / 60.0
                    waitEventValue:0
                            result:&rBusy2]);
        CHECK(rBusy2.succeeded);
        CHECK(!rBusy2.presentedImmediately);

        // Release the GPU gate and flush pending frame on DisplayLink tick.
        host.sharedEvent.signaledValue = gateVal;
        [host waitUntilIdle];
        CHECK([host notifyDisplayLinkTickWithDeltaTime:1.0 / 60.0]);
        [host waitUntilIdle];

        ObeliskHostFrameStats stats = host.frameStats;
        CHECK(stats.immediatePresents >= 2);
        CHECK(stats.displayLinkPresents == 1);
        CHECK(stats.framesPresented >= 3);
        [host shutdown];
    }
    printf("[PASS] test_layer_config_and_immediate_vs_coalesced_present\n");
    return 0;
}

static int test_already_at_refresh_blit_skip_and_lazy_fg_history(void) {
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);

        ObeliskPresenterConfig cfg = obelisk_host_default_presenter_config();
        cfg.refreshRateHz = 60.0;
        cfg.enableFrameGen = true;
        cfg.frameGenDropHysteresis = 3;
        cfg.frameGenRecoveryHysteresis = 5;
        cfg.alreadyAtRefreshRatio = 1.05;
        [host configurePresenter:cfg];

        ObeliskImportedSurface *src =
            [host createPrivateBackbufferWithWidth:320 height:180 pixelFormat:MTLPixelFormatBGRA8Unorm];
        id<MTLTexture> dst = makeSharedReadbackTexture(host.device, 320, 180);
        CHECK(src != nil && dst != nil);

        // 10 frames steady at 60 Hz: zero fgHistory allocation, zero blit, all skipped.
        for (int i = 0; i < 10; i++) {
            ObeliskPresentResult res;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&res]);
            CHECK(res.alreadyAtRefresh);
            CHECK(!res.allocatedFgHistory);
            CHECK(!res.performedFgHistoryBlit);
            CHECK(host.fgHistoryTexture == nil);
        }
        ObeliskHostFrameStats s1 = host.frameStats;
        CHECK(s1.fgHistoryAllocations == 0);
        CHECK(s1.fgHistoryBlits == 0);
        CHECK(s1.fgHistoryBlitsSkippedAtRefresh == 10);
        CHECK(!s1.hasFgHistoryAllocated);

        // 2 slow frames (33ms = 30fps): still below drop hysteresis (3), so still unallocated.
        for (int i = 0; i < 2; i++) {
            ObeliskPresentResult res;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&res]);
            CHECK(!res.alreadyAtRefresh);
            CHECK(!res.allocatedFgHistory);
            CHECK(host.fgHistoryTexture == nil);
        }

        // 3rd slow frame crosses hysteresis -> lazily allocates fgHistory and performs blit.
        ObeliskPresentResult rAlloc;
        CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&rAlloc]);
        CHECK(!rAlloc.alreadyAtRefresh);
        CHECK(rAlloc.allocatedFgHistory);
        CHECK(rAlloc.performedFgHistoryBlit);
        CHECK(host.fgHistoryTexture != nil);

        // Sustained recovery back at 60 Hz (5 frames) reclaims fgHistory.
        for (int i = 0; i < 5; i++) {
            ObeliskPresentResult res;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&res]);
            CHECK(res.alreadyAtRefresh);
        }
        CHECK(host.fgHistoryTexture == nil);
        ObeliskHostFrameStats s2 = host.frameStats;
        CHECK(s2.fgHistoryAllocations == 1);
        CHECK(s2.fgHistoryBlits == 1);
        CHECK(s2.fgHistoryBlitsSkippedAtRefresh == 15);
        CHECK(!s2.hasFgHistoryAllocated);
        [host waitUntilIdle];
        [host shutdown];
    }
    printf("[PASS] test_already_at_refresh_blit_skip_and_lazy_fg_history\n");
    return 0;
}

static int test_zero_copy_private_and_metalfx_spatial(void) {
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);

        ObeliskPresenterConfig cfg = obelisk_host_default_presenter_config();
        cfg.outputWidth = 1280;
        cfg.outputHeight = 720;
        cfg.enableSpatialScaling = true;
        [host configurePresenter:cfg];

        ObeliskImportedSurface *src =
            [host createPrivateBackbufferWithWidth:640 height:360 pixelFormat:MTLPixelFormatBGRA8Unorm];
        CHECK(src != nil);
        CHECK(src.isZeroCopyPrivate);
        fillTextureColor(host.commandQueue, src.texture, 0.0, 1.0, 0.0, 1.0);

        MTLTextureDescriptor *outDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:1280
                                                              height:720
                                                           mipmapped:NO];
        outDesc.storageMode = MTLStorageModePrivate;
        outDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> dst = [host.device newTextureWithDescriptor:outDesc];
        CHECK(dst != nil);

        ObeliskPresentResult res;
        CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&res]);
        [host waitUntilIdle];
        CHECK(res.succeeded);
        if (host.supportsSpatialScaler) {
            CHECK(res.usedSpatialScaler);
            CHECK(res.usedDirectMetalFXInput);
        }

        uint8_t px[4] = {0};
        readCenterPixelBGRA(host.commandQueue, dst, px);
        // Green in BGRA8Unorm: B=0, G=255, R=0, A=255.
        CHECK(px[0] <= 8 && px[1] >= 245 && px[2] <= 8 && px[3] >= 245);
        [host shutdown];
    }
    printf("[PASS] test_zero_copy_private_and_metalfx_spatial\n");
    return 0;
}

static int test_iosurface_and_mach_port_zero_copy_import(void) {
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);

        const uint32_t w = 256, h = 256;
        NSDictionary *props = @{
            (id)kIOSurfaceWidth: @(w),
            (id)kIOSurfaceHeight: @(h),
            (id)kIOSurfaceBytesPerElement: @4,
            (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
        };
        IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        CHECK(surface != NULL);

        mach_port_t port = IOSurfaceCreateMachPort(surface);
        CHECK(port != MACH_PORT_NULL);

        ObeliskImportedSurface *imported =
            [host importIOSurfaceMachPort:port
                              pixelFormat:MTLPixelFormatBGRA8Unorm
                                    usage:MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget];
        mach_port_deallocate(mach_task_self(), port);
        CFRelease(surface);

        CHECK(imported != nil);
        CHECK(imported.kind == OBELISK_SURFACE_IOSURFACE);
        CHECK(!imported.isZeroCopyPrivate);
        CHECK(imported.width == w && imported.height == h);

        fillTextureColor(host.commandQueue, imported.texture, 0.0, 0.0, 1.0, 1.0);
        id<MTLTexture> dst = makeSharedReadbackTexture(host.device, w, h);
        ObeliskPresentResult res;
        CHECK([host presentSurface:imported toTexture:dst deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&res]);
        [host waitUntilIdle];
        CHECK(res.succeeded && res.usedDirectScanout);

        uint8_t px[4] = {0};
        readCenterPixelBGRA(host.commandQueue, dst, px);
        // Blue in BGRA8Unorm: B=255, G=0, R=0, A=255.
        CHECK(px[0] >= 245 && px[1] <= 8 && px[2] <= 8 && px[3] >= 245);
        [host shutdown];
    }
    printf("[PASS] test_iosurface_and_mach_port_zero_copy_import\n");
    return 0;
}

static int test_screen_cache_invalidation_and_zero_hot_queries(void) {
    __block double scale = 2.0;
    __block double refresh = 60.0;
    __weak ObeliskScreenCache *weakCache = nil;

    @autoreleasepool {
        ObeliskScreenCache *cache = [[ObeliskScreenCache alloc] initWithScreenProvider:^ObeliskScreenMetrics {
            ObeliskScreenMetrics m = {
                .backingScaleFactor = scale,
                .refreshRateHz = refresh,
                .pixelWidth = (uint32_t)(1470 * scale),
                .pixelHeight = (uint32_t)(956 * scale),
                .displayID = 42,
                .generation = 0,
                .screenQueryCount = 0,
            };
            return m;
        }];
        weakCache = cache;

        ObeliskScreenMetrics m0 = cache.currentMetrics;
        CHECK(m0.generation == 1);
        CHECK(m0.screenQueryCount == 1);
        CHECK(fabs(m0.backingScaleFactor - 2.0) < 0.001);

        // 1000 hot reads must perform ZERO extra screen queries.
        for (int i = 0; i < 1000; i++) {
            ObeliskScreenMetrics m = cache.currentMetrics;
            CHECK(m.generation == 1);
            CHECK(m.screenQueryCount == 1);
        }

        // Screen parameters change notification invalidates cache and refreshes values.
        scale = 1.0;
        refresh = 120.0;
        [[NSNotificationCenter defaultCenter]
            postNotificationName:NSApplicationDidChangeScreenParametersNotification
                          object:nil];

        ObeliskScreenMetrics m1 = cache.currentMetrics;
        CHECK(m1.generation == 2);
        CHECK(m1.screenQueryCount == 2);
        CHECK(fabs(m1.backingScaleFactor - 1.0) < 0.001);
        CHECK(fabs(m1.refreshRateHz - 120.0) < 0.001);
        cache = nil;
    }

    CHECK(weakCache == nil);
    // Posting notification after deallocation must be safe.
    [[NSNotificationCenter defaultCenter]
        postNotificationName:NSApplicationDidChangeScreenParametersNotification
                      object:nil];

    printf("[PASS] test_screen_cache_invalidation_and_zero_hot_queries\n");
    return 0;
}

static int test_split_audio_queues_and_ring_buffer(void) {
    @autoreleasepool {
        ObeliskAudioRouter *router = [[ObeliskAudioRouter alloc] init];
        CHECK(router.outputQueue != router.inputQueue);

        dispatch_semaphore_t wedgeInput = dispatch_semaphore_create(0);
        dispatch_semaphore_t inputEntered = dispatch_semaphore_create(0);
        dispatch_async(router.inputQueue, ^{
            dispatch_semaphore_signal(inputEntered);
            dispatch_semaphore_wait(wedgeInput, DISPATCH_TIME_FOREVER);
        });
        dispatch_semaphore_wait(inputEntered, DISPATCH_TIME_FOREVER);

        // While inputQueue is completely wedged, 100 playback tasks on outputQueue complete quickly.
        dispatch_group_t outGroup = dispatch_group_create();
        __block atomic_int completed = 0;
        for (int i = 0; i < 100; i++) {
            dispatch_group_async(outGroup, router.outputQueue, ^{
                atomic_fetch_add(&completed, 1);
            });
        }
        long waitRc = dispatch_group_wait(outGroup, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC));
        CHECK(waitRc == 0);
        CHECK(atomic_load(&completed) == 100);

        dispatch_semaphore_signal(wedgeInput);
        dispatch_sync(router.inputQueue, ^{});
    }

    // Ring buffer wrap-around and overflow check.
    ObeliskAudioRingRef ring = obelisk_audio_ring_create(8, 2);
    CHECK(ring != NULL);
    int16_t inA[12];
    for (int i = 0; i < 12; i++) {
        inA[i] = (int16_t)(100 + i);
    }
    CHECK(obelisk_audio_ring_write(ring, inA, 6) == 6);
    CHECK(obelisk_audio_ring_available(ring) == 6);

    int16_t outA[8] = {0};
    CHECK(obelisk_audio_ring_read(ring, outA, 4) == 4);
    for (int i = 0; i < 8; i++) {
        CHECK(outA[i] == (int16_t)(100 + i));
    }
    CHECK(obelisk_audio_ring_available(ring) == 2);

    // Write 6 more frames -> wraps around capacity 8. Requesting 8 writes only remaining 6.
    int16_t inB[16];
    for (int i = 0; i < 16; i++) {
        inB[i] = (int16_t)(200 + i);
    }
    CHECK(obelisk_audio_ring_write(ring, inB, 8) == 6);
    CHECK(obelisk_audio_ring_available(ring) == 8);

    int16_t outB[16] = {0};
    CHECK(obelisk_audio_ring_read(ring, outB, 8) == 8);
    CHECK(outB[0] == 108 && outB[3] == 111);
    CHECK(outB[4] == 200 && outB[15] == 211);
    CHECK(obelisk_audio_ring_available(ring) == 0);
    obelisk_audio_ring_destroy(ring);

    printf("[PASS] test_split_audio_queues_and_ring_buffer\n");
    return 0;
}

static int test_zero_leak_teardown(void) {
    __weak ObeliskMetalHost *weakHost = nil;
    __weak ObeliskImportedSurface *weakSurface = nil;
    __weak CAMetalLayer *weakLayer = nil;
    __weak ObeliskScreenCache *weakCache = nil;
    __weak ObeliskAudioRouter *weakAudio = nil;
    __weak id<MTLTexture> weakFgHistory = nil;

    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);
        weakHost = host;
        weakCache = host.screenCache;
        weakAudio = host.audioRouter;

        ObeliskPresenterConfig cfg = obelisk_host_default_presenter_config();
        cfg.refreshRateHz = 60.0;
        cfg.enableFrameGen = true;
        cfg.frameGenDropHysteresis = 1;
        [host configurePresenter:cfg];

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.drawableSize = CGSizeMake(128, 128);
        weakLayer = layer;
        [host attachMetalLayer:layer];

        ObeliskImportedSurface *surf =
            [host createPrivateBackbufferWithWidth:128 height:128 pixelFormat:MTLPixelFormatBGRA8Unorm];
        weakSurface = surf;

        id<MTLTexture> dst = makeSharedReadbackTexture(host.device, 128, 128);
        ObeliskPresentResult res;
        CHECK([host presentSurface:surf toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&res]);
        weakFgHistory = host.fgHistoryTexture;
        CHECK(weakFgHistory != nil);

        [host shutdown];
        layer = nil;
        surf = nil;
        dst = nil;
        host = nil;
        [CATransaction flush];
    }

    CHECK(weakHost == nil);
    CHECK(weakSurface == nil);
    CHECK(weakLayer == nil);
    CHECK(weakCache == nil);
    CHECK(weakAudio == nil);
    CHECK(weakFgHistory == nil);
    printf("[PASS] test_zero_leak_teardown\n");
    return 0;
}

int main(void) {
    if (test_unified_queue_and_c_abi() != 0) return 1;
    if (test_layer_config_and_immediate_vs_coalesced_present() != 0) return 1;
    if (test_already_at_refresh_blit_skip_and_lazy_fg_history() != 0) return 1;
    if (test_zero_copy_private_and_metalfx_spatial() != 0) return 1;
    if (test_iosurface_and_mach_port_zero_copy_import() != 0) return 1;
    if (test_screen_cache_invalidation_and_zero_hot_queries() != 0) return 1;
    if (test_split_audio_queues_and_ring_buffer() != 0) return 1;
    if (test_zero_leak_teardown() != 0) return 1;
    printf("ALL OBELISK HOST OBJC TESTS PASSED\n");
    return 0;
}
