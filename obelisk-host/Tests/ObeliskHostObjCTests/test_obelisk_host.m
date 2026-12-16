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
#include <unistd.h>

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

static int test_coalescing_signals_and_delta_time_preservation(void) {
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);

        ObeliskPresenterConfig cfg = obelisk_host_default_presenter_config();
        cfg.refreshRateHz = 60.0;
        cfg.enableFrameGen = true;
        cfg.frameGenDropHysteresis = 1;
        [host configurePresenter:cfg];

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.drawableSize = CGSizeMake(128, 128);
        [host attachMetalLayer:layer];
        CHECK(layer.framebufferOnly == YES);
        CHECK(layer.presentsWithTransaction == NO);

        ObeliskImportedSurface *surf =
            [host createPrivateBackbufferWithWidth:128 height:128 pixelFormat:MTLPixelFormatBGRA8Unorm];
        CHECK(surf != nil);

        // Hold GPU gate on frame 1 so frames 2 and 3 coalesce into pending slot.
        uint64_t gateVal = [host nextSignalValue];
        ObeliskPresentResult r1;
        CHECK([host presentSurface:surf toLayer:layer deltaTimeSeconds:1.0 / 60.0 waitEventValue:gateVal result:&r1]);
        CHECK(r1.succeeded && r1.presentedImmediately && r1.signalValue > 0);

        ObeliskPresentResult r2;
        CHECK([host presentSurface:surf toLayer:layer deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&r2]);
        CHECK(r2.succeeded && !r2.presentedImmediately && r2.signalValue > 0);

        ObeliskPresentResult r3;
        CHECK([host presentSurface:surf toLayer:layer deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&r3]);
        CHECK(r3.succeeded && !r3.presentedImmediately && r3.signalValue > r2.signalValue);

        // Release gate, flush on 60Hz tick; pending 30fps dt (1/30) must be preserved so FG triggers.
        host.sharedEvent.signaledValue = gateVal;
        [host waitUntilIdle];
        CHECK([host notifyDisplayLinkTickWithDeltaTime:1.0 / 60.0]);
        [host waitUntilIdle];

        ObeliskHostFrameStats stats = host.frameStats;
        CHECK(stats.immediatePresents == 1);
        CHECK(stats.displayLinkPresents == 1);
        CHECK(stats.framesPresented == 2);
        CHECK(stats.immediatePresents + stats.displayLinkPresents == stats.framesPresented);
        CHECK(stats.fgHistoryAllocations == 1);
        CHECK(host.fgHistoryTexture != nil);
        CHECK(host.sharedEvent.signaledValue >= r3.signalValue);
        [host shutdown];
    }
    printf("[PASS] test_coalescing_signals_and_delta_time_preservation\n");
    return 0;
}

static int test_fg_history_reallocation_on_resize_and_format_change(void) {
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);

        ObeliskPresenterConfig cfg = obelisk_host_default_presenter_config();
        cfg.refreshRateHz = 60.0;
        cfg.enableFrameGen = true;
        cfg.frameGenDropHysteresis = 1;
        [host configurePresenter:cfg];

        ObeliskImportedSurface *s1 =
            [host createPrivateBackbufferWithWidth:160 height:90 pixelFormat:MTLPixelFormatBGRA8Unorm];
        id<MTLTexture> d1 = makeSharedReadbackTexture(host.device, 160, 90);
        ObeliskPresentResult r1;
        CHECK([host presentSurface:s1 toTexture:d1 deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&r1]);
        CHECK(r1.allocatedFgHistory && r1.performedFgHistoryBlit);
        CHECK(host.fgHistoryTexture.width == 160 && host.fgHistoryTexture.height == 90);

        // Resize + pixel format change while FG is active must reallocate fgHistory.
        ObeliskImportedSurface *s2 =
            [host createPrivateBackbufferWithWidth:320 height:180 pixelFormat:MTLPixelFormatRGBA8Unorm];
        MTLTextureDescriptor *d2Desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:320
                                                              height:180
                                                           mipmapped:NO];
        d2Desc.storageMode = MTLStorageModeShared;
        d2Desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> d2 = [host.device newTextureWithDescriptor:d2Desc];
        ObeliskPresentResult r2;
        CHECK([host presentSurface:s2 toTexture:d2 deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&r2]);
        CHECK(r2.allocatedFgHistory && r2.performedFgHistoryBlit);
        CHECK(host.fgHistoryTexture.width == 320 && host.fgHistoryTexture.height == 180);
        CHECK(host.fgHistoryTexture.pixelFormat == MTLPixelFormatRGBA8Unorm);
        CHECK(host.frameStats.fgHistoryAllocations == 2);

        [host waitUntilIdle];
        [host shutdown];
    }
    printf("[PASS] test_fg_history_reallocation_on_resize_and_format_change\n");
    return 0;
}

static int test_spatial_scaler_releases_textures_and_preserves_srgb_gamma(void) {
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        CHECK(host != nil);

        ObeliskPresenterConfig cfg = obelisk_host_default_presenter_config();
        cfg.enableSpatialScaling = true;
        cfg.enableFrameGen = true;
        [host configurePresenter:cfg];

        // M1: framebufferOnly remains YES even with spatial + FG enabled.
        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.drawableSize = CGSizeMake(128, 128);
        [host attachMetalLayer:layer];
        CHECK(layer.framebufferOnly == YES);
        CHECK(layer.presentsWithTransaction == NO);

        // H5: MetalFX spatial scaler must not pin input/output textures after encoding.
        __weak id<MTLTexture> weakSrcTex = nil;
        @autoreleasepool {
            ObeliskImportedSurface *src =
                [host createPrivateBackbufferWithWidth:160 height:90 pixelFormat:MTLPixelFormatBGRA8Unorm];
            weakSrcTex = src.texture;
            MTLTextureDescriptor *outDesc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                   width:320
                                                                  height:180
                                                               mipmapped:NO];
            outDesc.storageMode = MTLStorageModePrivate;
            outDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            id<MTLTexture> dst = [host.device newTextureWithDescriptor:outDesc];
            ObeliskPresentResult res;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&res]);
            [host waitUntilIdle];
            [host trimTransientResources];
            src = nil;
            dst = nil;
        }
        CHECK(weakSrcTex == nil);

        // M1: BGRA8Unorm_sRGB -> BGRA8Unorm preserves sRGB mid-gray (~128, not linear ~55).
        MTLTextureDescriptor *srgbDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                               width:64
                                                              height:64
                                                           mipmapped:NO];
        srgbDesc.storageMode = MTLStorageModeShared;
        srgbDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> srgbTex = [host.device newTextureWithDescriptor:srgbDesc];
        uint8_t midGray[4] = {128, 128, 128, 255};
        uint8_t row[64 * 4];
        for (int i = 0; i < 64; i++) {
            memcpy(row + i * 4, midGray, 4);
        }
        for (int y = 0; y < 64; y++) {
            [srgbTex replaceRegion:MTLRegionMake2D(0, (NSUInteger)y, 64, 1)
                       mipmapLevel:0
                         withBytes:row
                       bytesPerRow:64 * 4];
        }
        ObeliskImportedSurface *srgbSurf = [host importPrivateTexture:srgbTex];
        id<MTLTexture> unormDst = makeSharedReadbackTexture(host.device, 64, 64);
        ObeliskPresentResult srgbRes;
        CHECK([host presentSurface:srgbSurf toTexture:unormDst deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&srgbRes]);
        [host waitUntilIdle];
        uint8_t outPx[4] = {0};
        readCenterPixelBGRA(host.commandQueue, unormDst, outPx);
        CHECK(outPx[0] >= 120 && outPx[0] <= 136);
        CHECK(outPx[1] >= 120 && outPx[1] <= 136);
        CHECK(outPx[2] >= 120 && outPx[2] <= 136);

        [host shutdown];
    }
    printf("[PASS] test_spatial_scaler_releases_textures_and_preserves_srgb_gamma\n");
    return 0;
}

static int test_validation_nonfinite_shutdown_and_screen_cache_fixes(void) {
    @autoreleasepool {
        // H6 + H8: Background-thread ObeliskScreenCache + dynamic 60->120Hz tracking + no shutdown invalidate.
        __block double dynamicHz = 60.0;
        ObeliskScreenCache *cache = [[ObeliskScreenCache alloc] initWithScreenProvider:^ObeliskScreenMetrics {
            ObeliskScreenMetrics m = {
                .backingScaleFactor = 2.0,
                .refreshRateHz = dynamicHz,
                .pixelWidth = 2560,
                .pixelHeight = 1600,
                .displayID = 1,
            };
            return m;
        }];
        uint64_t beforeBgQueries = cache.currentMetrics.screenQueryCount;
        dispatch_semaphore_t bgDone = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            ObeliskScreenCache *bgCache = [[ObeliskScreenCache alloc] init];
            [bgCache invalidate];
            (void)bgCache.currentMetrics;
            dispatch_semaphore_signal(bgDone);
        });
        CHECK(dispatch_semaphore_wait(bgDone, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);

        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] initWithDevice:nil screenCache:cache audioRouter:nil];
        CHECK(host != nil);
        // Default refreshRateHz is 0.0 so cache updates are never shadowed.
        CHECK(host.presenterConfig.refreshRateHz == 0.0);

        dynamicHz = 120.0;
        [cache invalidate];
        ObeliskImportedSurface *s =
            [host createPrivateBackbufferWithWidth:64 height:64 pixelFormat:MTLPixelFormatBGRA8Unorm];
        id<MTLTexture> d = makeSharedReadbackTexture(host.device, 64, 64);

        // At 120Hz display, 1/60s (~16.67ms) is slower than refresh -> alreadyAtRefresh == NO.
        ObeliskPresentResult r120;
        CHECK([host presentSurface:s toTexture:d deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&r120]);
        CHECK(!r120.alreadyAtRefresh);

        // M4: NAN/INFINITY deltaTimeSeconds and refreshRateHz do not trigger false frame drops.
        ObeliskPresenterConfig badCfg = obelisk_host_default_presenter_config();
        badCfg.refreshRateHz = INFINITY;
        badCfg.alreadyAtRefreshRatio = NAN;
        [host configurePresenter:badCfg];
        CHECK(host.presenterConfig.refreshRateHz == 0.0);
        CHECK(host.presenterConfig.alreadyAtRefreshRatio > 0.0);
        ObeliskPresentResult rNan;
        CHECK([host presentSurface:s toTexture:d deltaTimeSeconds:NAN waitEventValue:0 result:&rNan]);
        CHECK(rNan.alreadyAtRefresh);

        // M2: Invalid dimensions / formats / IOSurface BPE mismatch / missing RenderTarget usage rejected.
        CHECK([host createPrivateBackbufferWithWidth:0 height:64 pixelFormat:MTLPixelFormatBGRA8Unorm] == nil);
        CHECK([host createPrivateBackbufferWithWidth:20000 height:64 pixelFormat:MTLPixelFormatBGRA8Unorm] == nil);
        CHECK([host createPrivateBackbufferWithWidth:64 height:64 pixelFormat:MTLPixelFormatInvalid] == nil);

        NSDictionary *props = @{
            (id)kIOSurfaceWidth: @64,
            (id)kIOSurfaceHeight: @64,
            (id)kIOSurfaceBytesPerElement: @4,
            (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
        };
        IOSurfaceRef ioSurf = IOSurfaceCreate((__bridge CFDictionaryRef)props);
        CHECK(ioSurf != NULL);
        CHECK([host importIOSurface:ioSurf pixelFormat:MTLPixelFormatRGBA16Float usage:MTLTextureUsageShaderRead] == nil);
        CFRelease(ioSurf);

        MTLTextureDescriptor *noRtDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:64
                                                              height:64
                                                           mipmapped:NO];
        noRtDesc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> noRtDst = [host.device newTextureWithDescriptor:noRtDesc];
        ObeliskPresentResult rFail;
        CHECK(![host presentSurface:s toTexture:noRtDst deltaTimeSeconds:1.0 / 60.0 waitEventValue:0 result:&rFail]);
        CHECK(!rFail.succeeded);

        // M4: Unsignaled waitEventValue unblocks immediately in shutdown (<< 5s timeout).
        uint64_t stuckVal = [host nextSignalValue] + 1000;
        ObeliskPresentResult rStuck;
        CHECK([host presentSurface:s toTexture:d deltaTimeSeconds:1.0 / 60.0 waitEventValue:stuckVal result:&rStuck]);
        uint64_t queriesBeforeShutdown = cache.currentMetrics.screenQueryCount;
        CHECK(queriesBeforeShutdown == beforeBgQueries + 1);

        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        [host shutdown];
        CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - t0;
        CHECK(elapsed < 1.5);
        // H6: shutdown must NOT call [_screenCache invalidate].
        CHECK(cache.currentMetrics.screenQueryCount == queriesBeforeShutdown);
    }
    printf("[PASS] test_validation_nonfinite_shutdown_and_screen_cache_fixes\n");
    return 0;
}

static int test_c_abi_audio_and_concurrent_ring_reset_and_property_races(void) {
    // M3: C ABI copy_output_queue / copy_input_queue
    CHECK(obelisk_audio_router_copy_output_queue(NULL) == nil);
    CHECK(obelisk_audio_router_copy_input_queue(NULL) == nil);
    ObeliskAudioRouterRef cRouter = obelisk_audio_router_create();
    CHECK(cRouter != NULL);
    dispatch_queue_t qOut = obelisk_audio_router_copy_output_queue(cRouter);
    dispatch_queue_t qIn = obelisk_audio_router_copy_input_queue(cRouter);
    CHECK(qOut != nil && qIn != nil && qOut != qIn);
    qOut = nil;
    qIn = nil;
    obelisk_audio_router_destroy(cRouter);

    // C2: Quiesced reset + concurrent SPSC + reset + available stress
    ObeliskAudioRingRef ring = obelisk_audio_ring_create(64, 2);
    CHECK(ring != NULL);
    CHECK(obelisk_audio_ring_capacity(ring) == 64);
    int16_t seed[32] = {0};
    CHECK(obelisk_audio_ring_write(ring, seed, 16) == 16);
    obelisk_audio_ring_reset(ring);
    CHECK(obelisk_audio_ring_available(ring) == 0);

    __block atomic_bool stop = false;
    dispatch_group_t grp = dispatch_group_create();
    dispatch_group_async(grp, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        int16_t buf[32] = {1};
        while (!atomic_load(&stop)) {
            (void)obelisk_audio_ring_write(ring, buf, 16);
        }
    });
    dispatch_group_async(grp, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        int16_t out[32] = {0};
        while (!atomic_load(&stop)) {
            (void)obelisk_audio_ring_read(ring, out, 16);
        }
    });
    dispatch_group_async(grp, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (int i = 0; i < 200; i++) {
            obelisk_audio_ring_reset(ring);
            size_t avail = obelisk_audio_ring_available(ring);
            assert(avail <= 64);
            usleep(100);
        }
        atomic_store(&stop, true);
    });
    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    obelisk_audio_ring_destroy(ring);

    // C3: Concurrent fgHistoryTexture / metalLayer getters racing with configurePresenter/trim
    @autoreleasepool {
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
        ObeliskPresenterConfig cfg = obelisk_host_default_presenter_config();
        cfg.refreshRateHz = 60.0;
        cfg.enableFrameGen = true;
        cfg.frameGenDropHysteresis = 1;
        [host configurePresenter:cfg];

        ObeliskImportedSurface *s =
            [host createPrivateBackbufferWithWidth:64 height:64 pixelFormat:MTLPixelFormatBGRA8Unorm];
        id<MTLTexture> d = makeSharedReadbackTexture(host.device, 64, 64);
        __block atomic_bool doneRace = false;
        dispatch_group_t rg = dispatch_group_create();
        dispatch_group_async(rg, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            while (!atomic_load(&doneRace)) {
                @autoreleasepool {
                    id<MTLTexture> t = host.fgHistoryTexture;
                    CAMetalLayer *l = host.metalLayer;
                    (void)t;
                    (void)l;
                }
            }
        });
        for (int i = 0; i < 40; i++) {
            @autoreleasepool {
                CAMetalLayer *l = [CAMetalLayer layer];
                l.drawableSize = CGSizeMake(64, 64);
                [host attachMetalLayer:l];
                [host presentSurface:s toTexture:d deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:NULL];
                [host trimTransientResources];
                [host attachMetalLayer:nil];
            }
        }
        atomic_store(&doneRace, true);
        dispatch_group_wait(rg, DISPATCH_TIME_FOREVER);
        [host waitUntilIdle];
        [host shutdown];
    }

    printf("[PASS] test_c_abi_audio_and_concurrent_ring_reset_and_property_races\n");
    return 0;
}

@interface _ObeliskHookedScreenCache : ObeliskScreenCache
@property (nonatomic, copy, nullable) void (^onMetricsRead)(void);
@end

@implementation _ObeliskHookedScreenCache
- (ObeliskScreenMetrics)currentMetrics {
    void (^hook)(void) = self.onMetricsRead;
    if (hook != nil) {
        hook();
    }
    return [super currentMetrics];
}
@end

static int test_resource_epoch_prevents_stale_resurrection(void) {
    @autoreleasepool {
        _ObeliskHookedScreenCache *cache = [[_ObeliskHookedScreenCache alloc] initWithScreenProvider:^ObeliskScreenMetrics {
            ObeliskScreenMetrics m = {
                .backingScaleFactor = 2.0,
                .refreshRateHz = 60.0,
                .pixelWidth = 2560,
                .pixelHeight = 1600,
                .displayID = 1,
            };
            return m;
        }];
        ObeliskMetalHost *host = [[ObeliskMetalHost alloc] initWithDevice:nil screenCache:cache audioRouter:nil];
        CHECK(host != nil);

        ObeliskImportedSurface *src =
            [host createPrivateBackbufferWithWidth:128 height:128 pixelFormat:MTLPixelFormatBGRA8Unorm];
        id<MTLTexture> dst = makeSharedReadbackTexture(host.device, 128, 128);
        CHECK(src != nil && dst != nil);

        // Case A: configurePresenter(enableFrameGen: false) mid-present must not resurrect fgHistory.
        ObeliskPresenterConfig fgCfg = obelisk_host_default_presenter_config();
        fgCfg.refreshRateHz = 60.0;
        fgCfg.enableFrameGen = true;
        fgCfg.frameGenDropHysteresis = 1;
        [host configurePresenter:fgCfg];

        __weak id<MTLTexture> weakFg = nil;
        @autoreleasepool {
            ObeliskPresentResult rSeed;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&rSeed]);
            weakFg = host.fgHistoryTexture;
            CHECK(weakFg != nil);
            CHECK(host.frameStats.hasFgHistoryAllocated);
        }

        __weak _ObeliskHookedScreenCache *weakCache = cache;
        cache.onMetricsRead = ^{
            weakCache.onMetricsRead = nil;
            ObeliskPresenterConfig disabledCfg = obelisk_host_default_presenter_config();
            disabledCfg.refreshRateHz = 60.0;
            disabledCfg.enableFrameGen = false;
            [host configurePresenter:disabledCfg];
        };

        @autoreleasepool {
            ObeliskPresentResult rRace;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&rRace]);
            CHECK(rRace.succeeded);
        }
        [host waitUntilIdle];
        CHECK(host.fgHistoryTexture == nil);
        CHECK(!host.frameStats.hasFgHistoryAllocated);
        CHECK(weakFg == nil);

        // Case B: trimTransientResources mid-present must not resurrect fgHistory or belowRefreshStreak.
        fgCfg.frameGenDropHysteresis = 2;
        [host configurePresenter:fgCfg];
        for (int i = 0; i < 2; i++) {
            ObeliskPresentResult rWarm;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&rWarm]);
        }
        CHECK(host.fgHistoryTexture != nil);

        cache.onMetricsRead = ^{
            weakCache.onMetricsRead = nil;
            [host trimTransientResources];
        };
        @autoreleasepool {
            ObeliskPresentResult rTrimRace;
            CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&rTrimRace]);
            CHECK(rTrimRace.succeeded);
        }
        [host waitUntilIdle];
        CHECK(host.fgHistoryTexture == nil);
        CHECK(!host.frameStats.hasFgHistoryAllocated);

        ObeliskPresentResult r1;
        CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&r1]);
        CHECK(!r1.allocatedFgHistory);
        CHECK(host.fgHistoryTexture == nil);

        ObeliskPresentResult r2;
        CHECK([host presentSurface:src toTexture:dst deltaTimeSeconds:1.0 / 30.0 waitEventValue:0 result:&r2]);
        CHECK(r2.allocatedFgHistory);
        CHECK(host.fgHistoryTexture != nil);

        [host waitUntilIdle];
        [host shutdown];
    }
    printf("[PASS] test_resource_epoch_prevents_stale_resurrection\n");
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
    if (test_coalescing_signals_and_delta_time_preservation() != 0) return 1;
    if (test_fg_history_reallocation_on_resize_and_format_change() != 0) return 1;
    if (test_spatial_scaler_releases_textures_and_preserves_srgb_gamma() != 0) return 1;
    if (test_validation_nonfinite_shutdown_and_screen_cache_fixes() != 0) return 1;
    if (test_c_abi_audio_and_concurrent_ring_reset_and_property_races() != 0) return 1;
    if (test_resource_epoch_prevents_stale_resurrection() != 0) return 1;
    printf("ALL OBELISK HOST OBJC TESTS PASSED\n");
    return 0;
}
