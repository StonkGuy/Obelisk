#ifndef OBELISK_HOST_H
#define OBELISK_HOST_H

#include <IOSurface/IOSurfaceRef.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef enum ObeliskSurfaceKind {
    OBELISK_SURFACE_PRIVATE_TEXTURE = 0,
    OBELISK_SURFACE_IOSURFACE = 1,
} ObeliskSurfaceKind;

typedef struct ObeliskPresenterConfig {
    uint32_t outputWidth;
    uint32_t outputHeight;
    double refreshRateHz;
    bool enableSpatialScaling;
    bool enableFrameGen;
    bool directScanoutPreferred;
    uint32_t frameGenDropHysteresis;
    uint32_t frameGenRecoveryHysteresis;
    double alreadyAtRefreshRatio;
} ObeliskPresenterConfig;

typedef struct ObeliskPresentResult {
    bool succeeded;
    bool presentedImmediately;
    bool usedDirectScanout;
    bool usedSpatialScaler;
    bool usedDirectMetalFXInput;
    bool alreadyAtRefresh;
    bool allocatedFgHistory;
    bool performedFgHistoryBlit;
    bool generatedInterpolatedFrame;
    uint64_t signalValue;
} ObeliskPresentResult;

typedef struct ObeliskHostFrameStats {
    uint64_t framesPresented;
    uint64_t immediatePresents;
    uint64_t displayLinkPresents;
    uint64_t directScanoutPresents;
    uint64_t spatialScaledPresents;
    uint64_t directMetalFXInputs;
    uint64_t interpolatedFrames;
    uint64_t fgHistoryBlits;
    uint64_t fgHistoryBlitsSkippedAtRefresh;
    uint64_t fgHistoryAllocations;
    uint64_t zeroCopyPrivateImports;
    uint64_t iosurfaceImports;
    uint32_t inFlightFrames;
    bool hasFgHistoryAllocated;
} ObeliskHostFrameStats;

typedef struct ObeliskScreenMetrics {
    double backingScaleFactor;
    double refreshRateHz;
    uint32_t pixelWidth;
    uint32_t pixelHeight;
    uint32_t displayID;
    uint64_t generation;
    uint64_t screenQueryCount;
} ObeliskScreenMetrics;

typedef struct ObeliskHostOpaque *ObeliskHostRef;
typedef struct ObeliskSurfaceOpaque *ObeliskSurfaceRef;
typedef struct ObeliskScreenCacheOpaque *ObeliskScreenCacheRef;
typedef struct ObeliskAudioRouterOpaque *ObeliskAudioRouterRef;
typedef struct ObeliskAudioRingOpaque *ObeliskAudioRingRef;

ObeliskPresenterConfig obelisk_host_default_presenter_config(void);

ObeliskHostRef _Nullable obelisk_host_create(void);
void obelisk_host_destroy(ObeliskHostRef _Nullable host);
void *_Nullable obelisk_host_device_raw(ObeliskHostRef _Nonnull host);
void *_Nullable obelisk_host_command_queue_raw(ObeliskHostRef _Nonnull host);
void *_Nullable obelisk_host_shared_event_raw(ObeliskHostRef _Nonnull host);
uint64_t obelisk_host_next_signal_value(ObeliskHostRef _Nonnull host);
void obelisk_host_wait_idle(ObeliskHostRef _Nonnull host);

ObeliskSurfaceRef _Nullable obelisk_host_create_private_backbuffer(
    ObeliskHostRef _Nonnull host,
    uint32_t width,
    uint32_t height,
    uint32_t metalPixelFormat
);
ObeliskSurfaceRef _Nullable obelisk_host_import_private_texture(
    ObeliskHostRef _Nonnull host,
    void *_Nonnull metalTexturePtr
);
ObeliskSurfaceRef _Nullable obelisk_host_import_iosurface(
    ObeliskHostRef _Nonnull host,
    IOSurfaceRef _Nonnull ioSurface,
    uint32_t metalPixelFormat,
    uint64_t metalTextureUsage
);
/*
 * Borrows `machPort`: the caller retains ownership of the Mach send right
 * and remains responsible for calling mach_port_deallocate().
 */
ObeliskSurfaceRef _Nullable obelisk_host_import_iosurface_mach_port(
    ObeliskHostRef _Nonnull host,
    mach_port_t machPort,
    uint32_t metalPixelFormat,
    uint64_t metalTextureUsage
);
void *_Nullable obelisk_surface_texture_raw(ObeliskSurfaceRef _Nonnull surface);
bool obelisk_surface_is_zero_copy_private(ObeliskSurfaceRef _Nonnull surface);
uint32_t obelisk_surface_width(ObeliskSurfaceRef _Nonnull surface);
uint32_t obelisk_surface_height(ObeliskSurfaceRef _Nonnull surface);
void obelisk_surface_release(ObeliskSurfaceRef _Nullable surface);

void obelisk_host_configure_presenter(
    ObeliskHostRef _Nonnull host,
    ObeliskPresenterConfig config
);
void obelisk_host_attach_metal_layer(
    ObeliskHostRef _Nonnull host,
    void *_Nullable caMetalLayerPtr
);
ObeliskPresentResult obelisk_host_present_to_layer(
    ObeliskHostRef _Nonnull host,
    ObeliskSurfaceRef _Nonnull surface,
    void *_Nonnull caMetalLayerPtr,
    double deltaTimeSeconds,
    uint64_t waitEventValue
);
ObeliskPresentResult obelisk_host_present_to_texture(
    ObeliskHostRef _Nonnull host,
    ObeliskSurfaceRef _Nonnull surface,
    void *_Nonnull destinationTexturePtr,
    double deltaTimeSeconds,
    uint64_t waitEventValue
);
bool obelisk_host_notify_display_link_tick(
    ObeliskHostRef _Nonnull host,
    double deltaTimeSeconds
);
void obelisk_host_trim_transient_resources(ObeliskHostRef _Nonnull host);
ObeliskHostFrameStats obelisk_host_get_frame_stats(ObeliskHostRef _Nonnull host);
bool obelisk_host_supports_spatial_scaler(ObeliskHostRef _Nonnull host);
bool obelisk_host_supports_frame_interpolator(ObeliskHostRef _Nonnull host);

ObeliskScreenCacheRef _Nonnull obelisk_screen_cache_create(void);
ObeliskScreenMetrics obelisk_screen_cache_metrics(ObeliskScreenCacheRef _Nonnull cache);
void obelisk_screen_cache_set_display_id(ObeliskScreenCacheRef _Nonnull cache, uint32_t displayID);
void obelisk_screen_cache_invalidate(ObeliskScreenCacheRef _Nonnull cache);
void obelisk_screen_cache_destroy(ObeliskScreenCacheRef _Nullable cache);

ObeliskAudioRouterRef _Nonnull obelisk_audio_router_create(void);
/* Returns a retained dispatch_queue_t (+1); non-ARC C callers must call dispatch_release(). */
dispatch_queue_t _Nullable obelisk_audio_router_copy_output_queue(
    ObeliskAudioRouterRef _Nullable router
) OS_OBJECT_RETURNS_RETAINED;
/* Returns a retained dispatch_queue_t (+1); non-ARC C callers must call dispatch_release(). */
dispatch_queue_t _Nullable obelisk_audio_router_copy_input_queue(
    ObeliskAudioRouterRef _Nullable router
) OS_OBJECT_RETURNS_RETAINED;
void obelisk_audio_router_destroy(ObeliskAudioRouterRef _Nullable router);

/*
 * Single-producer / single-consumer (SPSC) lock-free PCM ring buffer.
 * `write` must be called by at most one producer thread at a time; `read`
 * must be called by at most one consumer thread at a time.
 */
ObeliskAudioRingRef _Nullable obelisk_audio_ring_create(size_t capacityFrames, uint32_t channels);
size_t obelisk_audio_ring_capacity(ObeliskAudioRingRef _Nullable ring);
size_t obelisk_audio_ring_write(
    ObeliskAudioRingRef _Nonnull ring,
    const int16_t *_Nonnull samples,
    size_t frameCount
);
size_t obelisk_audio_ring_read(
    ObeliskAudioRingRef _Nonnull ring,
    int16_t *_Nonnull outSamples,
    size_t maxFrames
);
size_t obelisk_audio_ring_available(ObeliskAudioRingRef _Nonnull ring);
/*
 * Resets immediately when producer and consumer are quiesced; if either side
 * is active, schedules a consumer-side drain on the next read without risking
 * unsigned index underflow.
 */
void obelisk_audio_ring_reset(ObeliskAudioRingRef _Nonnull ring);
void obelisk_audio_ring_destroy(ObeliskAudioRingRef _Nullable ring);

#ifdef __cplusplus
}
#endif

#ifdef __OBJC__
NS_ASSUME_NONNULL_BEGIN

typedef ObeliskScreenMetrics (^ObeliskScreenMetricsProvider)(void);

@interface ObeliskImportedSurface : NSObject
@property (nonatomic, readonly) ObeliskSurfaceKind kind;
@property (nonatomic, readonly) id<MTLTexture> texture;
@property (nonatomic, readonly, nullable) IOSurfaceRef ioSurface;
@property (nonatomic, readonly) uint32_t width;
@property (nonatomic, readonly) uint32_t height;
@property (nonatomic, readonly, getter=isZeroCopyPrivate) BOOL zeroCopyPrivate;
@end

@interface ObeliskScreenCache : NSObject
@property (nonatomic, readonly) ObeliskScreenMetrics currentMetrics;
@property (nonatomic, readonly) uint32_t targetDisplayID;
- (instancetype)init;
- (instancetype)initWithScreenProvider:(nullable ObeliskScreenMetricsProvider)provider NS_DESIGNATED_INITIALIZER;
- (void)setTargetDisplayID:(uint32_t)displayID;
- (void)invalidate;
@end

@interface ObeliskAudioRouter : NSObject
@property (nonatomic, readonly) dispatch_queue_t outputQueue;
@property (nonatomic, readonly) dispatch_queue_t inputQueue;
- (instancetype)init NS_DESIGNATED_INITIALIZER;
@end

@interface ObeliskMetalHost : NSObject
@property (nonatomic, readonly) id<MTLDevice> device;
@property (nonatomic, readonly) id<MTLCommandQueue> commandQueue;
@property (nonatomic, readonly) id<MTLSharedEvent> sharedEvent;
@property (nonatomic, readonly) ObeliskScreenCache *screenCache;
@property (nonatomic, readonly) ObeliskAudioRouter *audioRouter;
@property (nonatomic, readonly, nullable) id<MTLTexture> fgHistoryTexture;
@property (nonatomic, readonly, nullable, weak) CAMetalLayer *metalLayer;
@property (nonatomic, readonly) ObeliskPresenterConfig presenterConfig;
@property (nonatomic, readonly) ObeliskHostFrameStats frameStats;
@property (nonatomic, readonly) BOOL supportsSpatialScaler;
@property (nonatomic, readonly) BOOL supportsFrameInterpolator;

- (instancetype)init;
- (nullable instancetype)initWithDevice:(nullable id<MTLDevice>)device
                            screenCache:(nullable ObeliskScreenCache *)screenCache
                            audioRouter:(nullable ObeliskAudioRouter *)audioRouter NS_DESIGNATED_INITIALIZER;

- (uint64_t)nextSignalValue;
- (void)configurePresenter:(ObeliskPresenterConfig)config;
- (void)attachMetalLayer:(nullable CAMetalLayer *)layer NS_SWIFT_NAME(attachMetalLayer(_:));

- (nullable ObeliskImportedSurface *)createPrivateBackbufferWithWidth:(uint32_t)width
                                                               height:(uint32_t)height
                                                          pixelFormat:(MTLPixelFormat)pixelFormat;
- (nullable ObeliskImportedSurface *)importPrivateTexture:(id<MTLTexture>)texture;
- (nullable ObeliskImportedSurface *)importIOSurface:(IOSurfaceRef)surface
                                         pixelFormat:(MTLPixelFormat)pixelFormat
                                               usage:(MTLTextureUsage)usage
    NS_SWIFT_NAME(importIOSurface(_:pixelFormat:usage:));
- (nullable ObeliskImportedSurface *)importIOSurfaceMachPort:(mach_port_t)port
                                                 pixelFormat:(MTLPixelFormat)pixelFormat
                                                       usage:(MTLTextureUsage)usage;

- (BOOL)presentSurface:(ObeliskImportedSurface *)surface
               toLayer:(CAMetalLayer *)layer
      deltaTimeSeconds:(double)deltaTimeSeconds
        waitEventValue:(uint64_t)waitEventValue
                result:(nullable ObeliskPresentResult *)outResult;

- (BOOL)presentSurface:(ObeliskImportedSurface *)surface
             toTexture:(id<MTLTexture>)destinationTexture
      deltaTimeSeconds:(double)deltaTimeSeconds
        waitEventValue:(uint64_t)waitEventValue
                result:(nullable ObeliskPresentResult *)outResult;

- (BOOL)notifyDisplayLinkTickWithDeltaTime:(double)deltaTimeSeconds;
- (void)trimTransientResources;
- (void)waitUntilIdle;
- (void)shutdown;
@end

NS_ASSUME_NONNULL_END
#endif

#endif /* OBELISK_HOST_H */
