#import "ObeliskHost.h"
#import <os/lock.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>

static const uint32_t kObeliskMaxTextureDim = 16384;

static NSString *const kObeliskPassthroughShaderSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VSOut { float4 pos [[position]]; float2 uv; };\n"
     "vertex VSOut obelisk_blit_vs(uint vid [[vertex_id]]) {\n"
     "    float2 pos = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? -3.0 : 1.0);\n"
     "    float2 uv  = float2((vid == 1) ? 2.0 :  0.0, (vid == 2) ?  2.0 : 0.0);\n"
     "    VSOut o; o.pos = float4(pos, 0.0, 1.0); o.uv = uv; return o;\n"
     "}\n"
     "static inline float3 obelisk_linear_to_srgb(float3 c) {\n"
     "    float3 v = clamp(select(float3(0.0), c, isfinite(c)), 0.0, 1.0);\n"
     "    float3 lo = v * 12.92;\n"
     "    float3 hi = 1.055 * pow(max(v, float3(0.0031308)), float3(1.0 / 2.4)) - 0.055;\n"
     "    return select(lo, hi, v > float3(0.0031308));\n"
     "}\n"
     "static inline float3 obelisk_srgb_to_linear(float3 c) {\n"
     "    float3 v = clamp(select(float3(0.0), c, isfinite(c)), 0.0, 1.0);\n"
     "    float3 lo = v / 12.92;\n"
     "    float3 hi = pow((v + 0.055) / 1.055, float3(2.4));\n"
     "    return select(lo, hi, v > float3(0.04045));\n"
     "}\n"
     "fragment float4 obelisk_blit_fs(VSOut in [[stage_in]],\n"
     "                                texture2d<float> tex [[texture(0)]],\n"
     "                                constant uint &srgbMode [[buffer(0)]]) {\n"
     "    constexpr sampler s(filter::linear, address::clamp_to_edge);\n"
     "    float4 c = tex.sample(s, in.uv);\n"
     "    if (srgbMode == 1u) {\n"
     "        c.rgb = obelisk_linear_to_srgb(c.rgb);\n"
     "    } else if (srgbMode == 2u) {\n"
     "        c.rgb = obelisk_srgb_to_linear(c.rgb);\n"
     "    }\n"
     "    return c;\n"
     "}\n";

static size_t obeliskPixelFormatBytesPerElement(MTLPixelFormat fmt) {
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRG11B10Float:
            return 4;
        case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatRGBA16Unorm:
            return 8;
        case MTLPixelFormatRGBA32Float:
            return 16;
        default:
            return 0;
    }
}

static BOOL obeliskIsSrgbPixelFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatBGRA8Unorm_sRGB || fmt == MTLPixelFormatRGBA8Unorm_sRGB;
}

static BOOL obeliskIsLinearFloatPixelFormat(MTLPixelFormat fmt) {
    return fmt == MTLPixelFormatRGBA16Float || fmt == MTLPixelFormatRGBA32Float;
}

static uint32_t obeliskSrgbBlitMode(MTLPixelFormat srcFmt, MTLPixelFormat dstFmt) {
    BOOL srcLinearValues = obeliskIsSrgbPixelFormat(srcFmt) || obeliskIsLinearFloatPixelFormat(srcFmt);
    BOOL dstSrgbHardware = obeliskIsSrgbPixelFormat(dstFmt);
    BOOL dstLinearFloat = obeliskIsLinearFloatPixelFormat(dstFmt);
    if (srcLinearValues && !dstSrgbHardware && !dstLinearFloat) {
        return 1u;
    }
    if (!srcLinearValues && dstSrgbHardware) {
        return 2u;
    }
    return 0u;
}

@interface _ObeliskInFlightState : NSObject {
@public
    atomic_uint_fast32_t inFlight;
    dispatch_group_t group;
}
@end

@implementation _ObeliskInFlightState
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        atomic_init(&inFlight, 0);
        group = dispatch_group_create();
    }
    return self;
}
@end

@interface ObeliskImportedSurface ()
- (instancetype)initWithKind:(ObeliskSurfaceKind)kind
                     texture:(id<MTLTexture>)texture
                   ioSurface:(nullable IOSurfaceRef)ioSurface
             zeroCopyPrivate:(BOOL)zeroCopyPrivate;
@end

@implementation ObeliskImportedSurface

- (instancetype)initWithKind:(ObeliskSurfaceKind)kind
                     texture:(id<MTLTexture>)texture
                   ioSurface:(nullable IOSurfaceRef)ioSurface
             zeroCopyPrivate:(BOOL)zeroCopyPrivate {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    _kind = kind;
    _texture = texture;
    _ioSurface = ioSurface != NULL ? (IOSurfaceRef)CFRetain(ioSurface) : NULL;
    _width = (uint32_t)texture.width;
    _height = (uint32_t)texture.height;
    _zeroCopyPrivate = zeroCopyPrivate;
    return self;
}

- (void)dealloc {
    if (_ioSurface != NULL) {
        CFRelease(_ioSurface);
        _ioSurface = NULL;
    }
}

@end

@implementation ObeliskMetalHost {
    os_unfair_lock _lock;
    pthread_mutex_t _presentMutex;
    BOOL _presentMutexInit;
    _ObeliskInFlightState *_inFlightState;
    atomic_uint_fast64_t _nextSignal;
    ObeliskPresenterConfig _config;
    ObeliskHostFrameStats _stats;

    __weak CAMetalLayer *_metalLayer;

    id<MTLFXSpatialScaler> _spatialScaler;
    MTLPixelFormat _spatialInputFormat;
    MTLPixelFormat _spatialOutputFormat;
    NSUInteger _spatialInputWidth;
    NSUInteger _spatialInputHeight;
    NSUInteger _spatialOutputWidth;
    NSUInteger _spatialOutputHeight;

    id<MTLTexture> _spatialInputTexture;
    id<MTLTexture> _spatialOutputTexture;
    id<MTLTexture> _fgHistoryTexture;
    id<NSObject> _frameInterpolator;
    MTLPixelFormat _interpInputFormat;
    MTLPixelFormat _interpOutputFormat;
    NSUInteger _interpInputWidth;
    NSUInteger _interpInputHeight;
    NSUInteger _interpOutputWidth;
    NSUInteger _interpOutputHeight;

    id<MTLRenderPipelineState> _blitPipeline;
    MTLPixelFormat _blitPipelineFormat;

    ObeliskImportedSurface *_pendingSurface;
    __weak CAMetalLayer *_pendingLayer;
    double _pendingDeltaTimeSeconds;
    uint64_t _pendingWaitEventValue;
    uint64_t _pendingSignalValue;
    uint64_t _maxWaitEventValue;

    uint32_t _belowRefreshStreak;
    uint32_t _atRefreshStreak;
    uint64_t _resourceEpoch;
    BOOL _shutDown;
}

ObeliskPresenterConfig obelisk_host_default_presenter_config(void) {
    ObeliskPresenterConfig cfg = {
        .outputWidth = 0,
        .outputHeight = 0,
        .refreshRateHz = 0.0,
        .enableSpatialScaling = false,
        .enableFrameGen = false,
        .directScanoutPreferred = true,
        .frameGenDropHysteresis = 3,
        .frameGenRecoveryHysteresis = 12,
        .alreadyAtRefreshRatio = 1.05,
    };
    return cfg;
}

- (instancetype)init {
    return [self initWithDevice:nil screenCache:nil audioRouter:nil];
}

- (nullable instancetype)initWithDevice:(nullable id<MTLDevice>)device
                            screenCache:(nullable ObeliskScreenCache *)screenCache
                            audioRouter:(nullable ObeliskAudioRouter *)audioRouter {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    id<MTLDevice> dev = device ?: MTLCreateSystemDefaultDevice();
    if (dev == nil) {
        return nil;
    }

    id<MTLCommandQueue> queue = [dev newCommandQueue];
    if (queue == nil) {
        return nil;
    }
    queue.label = @"com.zagrios.obelisk.host.unified-queue";

    id<MTLSharedEvent> event = [dev newSharedEvent];
    if (event == nil) {
        return nil;
    }
    event.label = @"com.zagrios.obelisk.host.shared-event";

    if (pthread_mutex_init(&_presentMutex, NULL) != 0) {
        return nil;
    }
    _presentMutexInit = YES;

    _lock = OS_UNFAIR_LOCK_INIT;
    _device = dev;
    _commandQueue = queue;
    _sharedEvent = event;
    _screenCache = screenCache ?: [[ObeliskScreenCache alloc] init];
    _audioRouter = audioRouter ?: [[ObeliskAudioRouter alloc] init];
    _inFlightState = [[_ObeliskInFlightState alloc] init];
    atomic_init(&_nextSignal, 0);

    _config = obelisk_host_default_presenter_config();
    memset(&_stats, 0, sizeof(_stats));
    return self;
}

- (void)dealloc {
    [self shutdown];
    if (_presentMutexInit) {
        pthread_mutex_destroy(&_presentMutex);
        _presentMutexInit = NO;
    }
}

- (nullable id<MTLTexture>)fgHistoryTexture {
    os_unfair_lock_lock(&_lock);
    id<MTLTexture> tex = _fgHistoryTexture;
    os_unfair_lock_unlock(&_lock);
    return tex;
}

- (nullable CAMetalLayer *)metalLayer {
    os_unfair_lock_lock(&_lock);
    CAMetalLayer *layer = _metalLayer;
    os_unfair_lock_unlock(&_lock);
    return layer;
}

- (uint64_t)nextSignalValue {
    return atomic_fetch_add_explicit(&_nextSignal, 1, memory_order_relaxed) + 1;
}

- (ObeliskPresenterConfig)presenterConfig {
    os_unfair_lock_lock(&_lock);
    ObeliskPresenterConfig copy = _config;
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (void)configurePresenter:(ObeliskPresenterConfig)config {
    if (!isfinite(config.refreshRateHz) || config.refreshRateHz < 0.0) {
        config.refreshRateHz = 0.0;
    }
    if (config.frameGenDropHysteresis == 0) {
        config.frameGenDropHysteresis = 3;
    }
    if (config.frameGenRecoveryHysteresis == 0) {
        config.frameGenRecoveryHysteresis = 12;
    }
    if (!isfinite(config.alreadyAtRefreshRatio) || config.alreadyAtRefreshRatio <= 0.0) {
        config.alreadyAtRefreshRatio = 1.05;
    }

    os_unfair_lock_lock(&_lock);
    _config = config;
    if (!config.enableFrameGen) {
        _belowRefreshStreak = 0;
        _atRefreshStreak = 0;
        _fgHistoryTexture = nil;
        _frameInterpolator = nil;
    }
    if (!config.enableSpatialScaling) {
        _spatialScaler = nil;
        _spatialInputTexture = nil;
        _spatialOutputTexture = nil;
    }
    if (!config.enableFrameGen || !config.enableSpatialScaling) {
        _resourceEpoch += 1;
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)configureMetalLayer:(CAMetalLayer *)layer forceAttachDefaults:(BOOL)forceDefaults {
    if (layer == nil) {
        return;
    }
    if (layer.device != _device) {
        layer.device = _device;
    }
    if (forceDefaults || layer.pixelFormat == MTLPixelFormatInvalid) {
        if (layer.pixelFormat != MTLPixelFormatBGRA8Unorm) {
            layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        }
    }
    if (forceDefaults || layer.maximumDrawableCount != 2) {
        layer.maximumDrawableCount = 2;
    }
    if (forceDefaults && !layer.opaque) {
        layer.opaque = YES;
    }
    if (forceDefaults && !layer.displaySyncEnabled) {
        layer.displaySyncEnabled = YES;
    }
    if (forceDefaults && !layer.allowsNextDrawableTimeout) {
        layer.allowsNextDrawableTimeout = YES;
    }
    if (layer.presentsWithTransaction) {
        layer.presentsWithTransaction = NO;
    }
    if (!layer.framebufferOnly) {
        layer.framebufferOnly = YES;
    }
}

- (void)attachMetalLayer:(nullable CAMetalLayer *)layer {
    os_unfair_lock_lock(&_lock);
    _metalLayer = layer;
    os_unfair_lock_unlock(&_lock);

    if (layer != nil) {
        [self configureMetalLayer:layer forceAttachDefaults:YES];
        if ([NSThread isMainThread]) {
            id delegate = layer.delegate;
            if ([delegate isKindOfClass:[NSView class]]) {
                NSView *view = (NSView *)delegate;
                NSNumber *screenNumber = view.window.screen.deviceDescription[@"NSScreenNumber"];
                if (screenNumber != nil && screenNumber.unsignedIntValue != 0) {
                    [_screenCache setTargetDisplayID:screenNumber.unsignedIntValue];
                }
            }
        }
    }
}

- (BOOL)supportsSpatialScaler {
    return [MTLFXSpatialScalerDescriptor supportsDevice:_device];
}

- (BOOL)supportsFrameInterpolator {
    if (@available(macOS 26.0, *)) {
        return [MTLFXFrameInterpolatorDescriptor supportsDevice:_device];
    }
    return NO;
}

- (nullable ObeliskImportedSurface *)createPrivateBackbufferWithWidth:(uint32_t)width
                                                               height:(uint32_t)height
                                                          pixelFormat:(MTLPixelFormat)pixelFormat {
    if (width == 0 || height == 0 || width > kObeliskMaxTextureDim || height > kObeliskMaxTextureDim ||
        obeliskPixelFormatBytesPerElement(pixelFormat) == 0) {
        return nil;
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> tex = [_device newTextureWithDescriptor:desc];
    if (tex == nil) {
        return nil;
    }
    tex.label = @"ObeliskHost.PrivateBackbuffer";
    return [self importPrivateTexture:tex];
}

- (nullable ObeliskImportedSurface *)importPrivateTexture:(id<MTLTexture>)texture {
    if (texture == nil || texture.device != _device ||
        texture.width == 0 || texture.height == 0 ||
        texture.width > kObeliskMaxTextureDim || texture.height > kObeliskMaxTextureDim) {
        return nil;
    }
    BOOL isPrivate = (texture.storageMode == MTLStorageModePrivate);
    if (isPrivate) {
        os_unfair_lock_lock(&_lock);
        _stats.zeroCopyPrivateImports += 1;
        os_unfair_lock_unlock(&_lock);
    }
    return [[ObeliskImportedSurface alloc] initWithKind:OBELISK_SURFACE_PRIVATE_TEXTURE
                                                texture:texture
                                              ioSurface:NULL
                                        zeroCopyPrivate:isPrivate];
}

- (nullable ObeliskImportedSurface *)importIOSurface:(IOSurfaceRef)surface
                                         pixelFormat:(MTLPixelFormat)pixelFormat
                                               usage:(MTLTextureUsage)usage {
    size_t expectedBpe = obeliskPixelFormatBytesPerElement(pixelFormat);
    if (surface == NULL || expectedBpe == 0) {
        return nil;
    }
    size_t planeCount = IOSurfaceGetPlaneCount(surface);
    if (planeCount > 1) {
        return nil;
    }
    size_t width = IOSurfaceGetWidth(surface);
    size_t height = IOSurfaceGetHeight(surface);
    if (width == 0 || height == 0 || width > kObeliskMaxTextureDim || height > kObeliskMaxTextureDim) {
        return nil;
    }
    size_t actualBpe = planeCount == 0
        ? IOSurfaceGetBytesPerElement(surface)
        : IOSurfaceGetBytesPerElementOfPlane(surface, 0);
    if (actualBpe != expectedBpe) {
        return nil;
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = usage != 0 ? usage : (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    id<MTLTexture> tex = [_device newTextureWithDescriptor:desc iosurface:surface plane:0];
    if (tex == nil) {
        return nil;
    }
    tex.label = @"ObeliskHost.ImportedIOSurface";
    os_unfair_lock_lock(&_lock);
    _stats.iosurfaceImports += 1;
    os_unfair_lock_unlock(&_lock);
    return [[ObeliskImportedSurface alloc] initWithKind:OBELISK_SURFACE_IOSURFACE
                                                texture:tex
                                              ioSurface:surface
                                        zeroCopyPrivate:NO];
}

- (nullable ObeliskImportedSurface *)importIOSurfaceMachPort:(mach_port_t)port
                                                 pixelFormat:(MTLPixelFormat)pixelFormat
                                                       usage:(MTLTextureUsage)usage {
    if (port == MACH_PORT_NULL) {
        return nil;
    }
    IOSurfaceRef surface = IOSurfaceLookupFromMachPort(port);
    if (surface == NULL) {
        return nil;
    }
    ObeliskImportedSurface *imported = [self importIOSurface:surface pixelFormat:pixelFormat usage:usage];
    CFRelease(surface);
    return imported;
}

- (nullable id<MTLFXSpatialScaler>)ensureSpatialScaler:(id<MTLFXSpatialScaler> _Nullable *)cachedScaler
                                           inputFormat:(MTLPixelFormat *)inFmt
                                          outputFormat:(MTLPixelFormat *)outFmt
                                            inputWidth:(NSUInteger *)inW
                                           inputHeight:(NSUInteger *)inH
                                           outputWidth:(NSUInteger *)outW
                                          outputHeight:(NSUInteger *)outH
                                              forInput:(id<MTLTexture>)src
                                                output:(id<MTLTexture>)dst
                                             recreated:(BOOL *)outRecreated {
    *outRecreated = NO;
    if (![MTLFXSpatialScalerDescriptor supportsDevice:_device]) {
        return nil;
    }
    if (*cachedScaler != nil &&
        *inW == src.width &&
        *inH == src.height &&
        *outW == dst.width &&
        *outH == dst.height &&
        *inFmt == src.pixelFormat &&
        *outFmt == dst.pixelFormat) {
        return *cachedScaler;
    }

    MTLFXSpatialScalerDescriptor *desc = [[MTLFXSpatialScalerDescriptor alloc] init];
    desc.inputWidth = src.width;
    desc.inputHeight = src.height;
    desc.outputWidth = dst.width;
    desc.outputHeight = dst.height;
    desc.colorTextureFormat = src.pixelFormat;
    desc.outputTextureFormat = dst.pixelFormat;
    desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;

    id<MTLFXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:_device];
    if (scaler == nil) {
        return nil;
    }
    *cachedScaler = scaler;
    *inW = src.width;
    *inH = src.height;
    *outW = dst.width;
    *outH = dst.height;
    *inFmt = src.pixelFormat;
    *outFmt = dst.pixelFormat;
    *outRecreated = YES;
    return scaler;
}

- (void)ensureFrameInterpolator:(id<NSObject> _Nullable *)cachedInterp
                    inputFormat:(MTLPixelFormat *)inFmt
                   outputFormat:(MTLPixelFormat *)outFmt
                     inputWidth:(NSUInteger *)inW
                    inputHeight:(NSUInteger *)inH
                    outputWidth:(NSUInteger *)outW
                   outputHeight:(NSUInteger *)outH
                      forSource:(id<MTLTexture>)src
                    destination:(id<MTLTexture>)dst
                hasMotionInputs:(BOOL)hasMotionInputs {
    if (*cachedInterp != nil &&
        (*inW != src.width || *inH != src.height || *outW != dst.width ||
         *outH != dst.height || *inFmt != src.pixelFormat || *outFmt != dst.pixelFormat)) {
        *cachedInterp = nil;
    }
    if (!hasMotionInputs) {
        return;
    }
    if (*cachedInterp != nil) {
        return;
    }
    if (@available(macOS 26.0, *)) {
        if (![MTLFXFrameInterpolatorDescriptor supportsDevice:_device]) {
            return;
        }
        MTLFXFrameInterpolatorDescriptor *desc = [[MTLFXFrameInterpolatorDescriptor alloc] init];
        desc.colorTextureFormat = src.pixelFormat;
        desc.outputTextureFormat = dst.pixelFormat;
        desc.depthTextureFormat = MTLPixelFormatDepth32Float;
        desc.motionTextureFormat = MTLPixelFormatRG16Float;
        desc.uiTextureFormat = MTLPixelFormatInvalid;
        desc.inputWidth = src.width;
        desc.inputHeight = src.height;
        desc.outputWidth = dst.width;
        desc.outputHeight = dst.height;
        id<MTLFXFrameInterpolator> interp = [desc newFrameInterpolatorWithDevice:_device];
        *cachedInterp = interp;
        if (interp != nil) {
            *inW = src.width;
            *inH = src.height;
            *outW = dst.width;
            *outH = dst.height;
            *inFmt = src.pixelFormat;
            *outFmt = dst.pixelFormat;
        }
    }
}

- (nullable id<MTLTexture>)ensurePrivateTexture:(__strong id<MTLTexture> _Nullable *)slot
                                          width:(NSUInteger)width
                                         height:(NSUInteger)height
                                    pixelFormat:(MTLPixelFormat)pixelFormat
                                          usage:(MTLTextureUsage)usage
                                          label:(NSString *)label {
    id<MTLTexture> existing = *slot;
    if (existing != nil &&
        existing.width == width &&
        existing.height == height &&
        existing.pixelFormat == pixelFormat &&
        (existing.usage & usage) == usage) {
        return existing;
    }
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                                                    width:width
                                                                                   height:height
                                                                                mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = usage;
    id<MTLTexture> tex = [_device newTextureWithDescriptor:desc];
    tex.label = label;
    *slot = tex;
    return tex;
}

- (nullable id<MTLRenderPipelineState>)ensureBlitPipeline:(id<MTLRenderPipelineState> _Nullable *)cachedPso
                                           pipelineFormat:(MTLPixelFormat *)cachedFmt
                                                forFormat:(MTLPixelFormat)pixelFormat {
    if (*cachedPso != nil && *cachedFmt == pixelFormat) {
        return *cachedPso;
    }
    NSError *err = nil;
    id<MTLLibrary> lib = [_device newLibraryWithSource:kObeliskPassthroughShaderSource options:nil error:&err];
    if (lib == nil) {
        return nil;
    }
    id<MTLFunction> vs = [lib newFunctionWithName:@"obelisk_blit_vs"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"obelisk_blit_fs"];
    if (vs == nil || fs == nil) {
        return nil;
    }
    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.colorAttachments[0].pixelFormat = pixelFormat;
    id<MTLRenderPipelineState> pso = [_device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (pso == nil) {
        return nil;
    }
    *cachedPso = pso;
    *cachedFmt = pixelFormat;
    return pso;
}

- (BOOL)encodeCopyFrom:(id<MTLTexture>)src
                    to:(id<MTLTexture>)dst
         commandBuffer:(id<MTLCommandBuffer>)cb
          blitPipeline:(id<MTLRenderPipelineState> _Nullable *)blitPso
    blitPipelineFormat:(MTLPixelFormat *)blitFmt {
    if (src.width == dst.width && src.height == dst.height && src.pixelFormat == dst.pixelFormat) {
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (blit == nil) {
            return NO;
        }
        blit.label = @"ObeliskHost.DirectBlit";
        [blit copyFromTexture:src
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1)
                    toTexture:dst
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        return YES;
    }

    if ((src.usage & MTLTextureUsageShaderRead) == 0 ||
        (dst.usage & MTLTextureUsageRenderTarget) == 0) {
        return NO;
    }

    id<MTLRenderPipelineState> pso = [self ensureBlitPipeline:blitPso
                                               pipelineFormat:blitFmt
                                                    forFormat:dst.pixelFormat];
    if (pso == nil) {
        return NO;
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    if (enc == nil) {
        return NO;
    }
    enc.label = @"ObeliskHost.PassthroughQuad";
    uint32_t srgbMode = obeliskSrgbBlitMode(src.pixelFormat, dst.pixelFormat);
    [enc setRenderPipelineState:pso];
    [enc setFragmentTexture:src atIndex:0];
    [enc setFragmentBytes:&srgbMode length:sizeof(srgbMode) atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return YES;
}

- (BOOL)presentLockedSurface:(ObeliskImportedSurface *)surface
                     toLayer:(nullable CAMetalLayer *)layer
                   toTexture:(nullable id<MTLTexture>)explicitDst
            deltaTimeSeconds:(double)deltaTimeSeconds
              waitEventValue:(uint64_t)waitEventValue
          pendingSignalValue:(uint64_t)pendingSignalValue
          isDisplayLinkFlush:(BOOL)isFlush
                      result:(nullable ObeliskPresentResult *)outResult {
    ObeliskPresentResult res;
    memset(&res, 0, sizeof(res));

    if (surface == nil || surface.texture == nil || surface.texture.device != _device ||
        (layer == nil && explicitDst == nil)) {
        if (outResult != NULL) {
            *outResult = res;
        }
        return NO;
    }
    if (explicitDst != nil && explicitDst.device != _device) {
        if (outResult != NULL) {
            *outResult = res;
        }
        return NO;
    }

    os_unfair_lock_lock(&_lock);
    if (_shutDown) {
        os_unfair_lock_unlock(&_lock);
        if (outResult != NULL) {
            *outResult = res;
        }
        return NO;
    }

    if (layer != nil && !isFlush) {
        uint32_t busy = atomic_load_explicit(&_inFlightState->inFlight, memory_order_acquire);
        if (busy > 0 || _pendingSurface != nil) {
            uint64_t newSig = [self nextSignalValue];
            uint64_t supersededSig = _pendingSignalValue;
            _pendingSurface = surface;
            _pendingLayer = layer;
            _pendingDeltaTimeSeconds = deltaTimeSeconds;
            if (waitEventValue > _pendingWaitEventValue) {
                _pendingWaitEventValue = waitEventValue;
            }
            _pendingSignalValue = newSig;
            os_unfair_lock_unlock(&_lock);

            if (supersededSig > 0) {
                id<MTLCommandBuffer> sigCb = [_commandQueue commandBuffer];
                if (sigCb != nil) {
                    sigCb.label = @"ObeliskHost.SupersededSignal";
                    [sigCb encodeSignalEvent:_sharedEvent value:supersededSig];
                    [sigCb commit];
                }
            }

            res.succeeded = YES;
            res.presentedImmediately = NO;
            res.signalValue = newSig;
            if (outResult != NULL) {
                *outResult = res;
            }
            return YES;
        }
    }

    ObeliskPresenterConfig cfg = _config;
    id<MTLFXSpatialScaler> spatialScaler = _spatialScaler;
    MTLPixelFormat spInFmt = _spatialInputFormat;
    MTLPixelFormat spOutFmt = _spatialOutputFormat;
    NSUInteger spInW = _spatialInputWidth;
    NSUInteger spInH = _spatialInputHeight;
    NSUInteger spOutW = _spatialOutputWidth;
    NSUInteger spOutH = _spatialOutputHeight;

    id<MTLTexture> spInTex = _spatialInputTexture;
    id<MTLTexture> spOutTex = _spatialOutputTexture;
    id<MTLTexture> fgHistory = _fgHistoryTexture;
    id<NSObject> frameInterp = _frameInterpolator;
    MTLPixelFormat interpInFmt = _interpInputFormat;
    MTLPixelFormat interpOutFmt = _interpOutputFormat;
    NSUInteger interpInW = _interpInputWidth;
    NSUInteger interpInH = _interpInputHeight;
    NSUInteger interpOutW = _interpOutputWidth;
    NSUInteger interpOutH = _interpOutputHeight;

    id<MTLRenderPipelineState> blitPso = _blitPipeline;
    MTLPixelFormat blitFmt = _blitPipelineFormat;
    uint32_t belowStreak = _belowRefreshStreak;
    uint32_t atStreak = _atRefreshStreak;
    uint64_t resourceEpoch = _resourceEpoch;
    if (waitEventValue > _maxWaitEventValue) {
        _maxWaitEventValue = waitEventValue;
    }
    os_unfair_lock_unlock(&_lock);

    ObeliskScreenMetrics screenMetrics = _screenCache.currentMetrics;

    id<CAMetalDrawable> drawable = nil;
    id<MTLTexture> dst = explicitDst;
    if (layer != nil) {
        [self configureMetalLayer:layer forceAttachDefaults:NO];
        drawable = [layer nextDrawable];
        if (drawable == nil) {
            if (outResult != NULL) {
                *outResult = res;
            }
            return NO;
        }
        dst = drawable.texture;
    }

    id<MTLTexture> src = surface.texture;
    id<MTLCommandBuffer> cb = [_commandQueue commandBuffer];
    if (cb == nil) {
        if (outResult != NULL) {
            *outResult = res;
        }
        return NO;
    }
    cb.label = @"ObeliskHost.Present";

    if (waitEventValue > 0) {
        [cb encodeWaitForEvent:_sharedEvent value:waitEventValue];
    }

    double refreshHz = (isfinite(cfg.refreshRateHz) && cfg.refreshRateHz > 0.0)
        ? cfg.refreshRateHz
        : screenMetrics.refreshRateHz;
    if (!isfinite(refreshHz) || refreshHz <= 0.0) {
        refreshHz = 60.0;
    }
    double ratio = (isfinite(cfg.alreadyAtRefreshRatio) && cfg.alreadyAtRefreshRatio > 0.0)
        ? cfg.alreadyAtRefreshRatio
        : 1.05;
    double targetInterval = 1.0 / refreshHz;
    BOOL validDt = isfinite(deltaTimeSeconds) && deltaTimeSeconds > 0.0;
    BOOL alreadyAtRefresh = (!validDt) || (deltaTimeSeconds <= (targetInterval * ratio));
    res.alreadyAtRefresh = alreadyAtRefresh;

    uint64_t addFgAllocations = 0;
    uint64_t addFgBlits = 0;
    uint64_t addFgSkipped = 0;
    uint64_t addDirectMetalFXInputs = 0;
    uint64_t addSpatialScaled = 0;
    uint64_t addDirectScanout = 0;

    if (cfg.enableFrameGen) {
        if (alreadyAtRefresh) {
            belowStreak = 0;
            atStreak += 1;
            addFgSkipped += 1;
            if (fgHistory != nil && atStreak >= cfg.frameGenRecoveryHysteresis) {
                fgHistory = nil;
                frameInterp = nil;
            }
        } else {
            atStreak = 0;
            belowStreak += 1;
            BOOL fgMismatch = (fgHistory != nil &&
                (fgHistory.width != src.width ||
                 fgHistory.height != src.height ||
                 fgHistory.pixelFormat != src.pixelFormat));
            if (fgMismatch && belowStreak < cfg.frameGenDropHysteresis) {
                fgHistory = nil;
                frameInterp = nil;
            }
            if ((fgHistory == nil || fgMismatch) && belowStreak >= cfg.frameGenDropHysteresis) {
                fgHistory = nil;
                fgHistory = [self ensurePrivateTexture:&fgHistory
                                                 width:src.width
                                                height:src.height
                                           pixelFormat:src.pixelFormat
                                                 usage:MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget
                                                 label:@"ObeliskHost.FgHistory"];
                if (fgHistory != nil) {
                    addFgAllocations += 1;
                    res.allocatedFgHistory = YES;
                }
                [self ensureFrameInterpolator:&frameInterp
                                  inputFormat:&interpInFmt
                                 outputFormat:&interpOutFmt
                                   inputWidth:&interpInW
                                  inputHeight:&interpInH
                                  outputWidth:&interpOutW
                                 outputHeight:&interpOutH
                                    forSource:src
                                  destination:dst
                              hasMotionInputs:NO];
            }
            if (fgHistory != nil &&
                fgHistory.width == src.width &&
                fgHistory.height == src.height &&
                fgHistory.pixelFormat == src.pixelFormat) {
                id<MTLBlitCommandEncoder> fgBlit = [cb blitCommandEncoder];
                if (fgBlit != nil) {
                    fgBlit.label = @"ObeliskHost.FgHistoryBlit";
                    [fgBlit copyFromTexture:src
                                sourceSlice:0
                                sourceLevel:0
                               sourceOrigin:MTLOriginMake(0, 0, 0)
                                 sourceSize:MTLSizeMake(src.width, src.height, 1)
                                  toTexture:fgHistory
                           destinationSlice:0
                           destinationLevel:0
                          destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [fgBlit endEncoding];
                    addFgBlits += 1;
                    res.performedFgHistoryBlit = YES;
                }
            }
        }
    }

    BOOL shouldSpatialScale = cfg.enableSpatialScaling &&
                              (src.width != dst.width || src.height != dst.height);
    BOOL scalerRecreated = NO;
    id<MTLFXSpatialScaler> scaler = shouldSpatialScale
        ? [self ensureSpatialScaler:&spatialScaler
                        inputFormat:&spInFmt
                       outputFormat:&spOutFmt
                         inputWidth:&spInW
                        inputHeight:&spInH
                        outputWidth:&spOutW
                       outputHeight:&spOutH
                           forInput:src
                             output:dst
                          recreated:&scalerRecreated]
        : nil;
    if (scalerRecreated) {
        spInTex = nil;
        spOutTex = nil;
    }

    BOOL encodedCopyOk = NO;
    if (scaler != nil) {
        MTLTextureUsage reqIn = scaler.colorTextureUsage;
        MTLTextureUsage reqOut = scaler.outputTextureUsage;

        id<MTLTexture> scalerInput = src;
        if (src.storageMode == MTLStorageModePrivate && (src.usage & reqIn) == reqIn) {
            res.usedDirectMetalFXInput = YES;
            addDirectMetalFXInputs += 1;
        } else {
            scalerInput = [self ensurePrivateTexture:&spInTex
                                               width:src.width
                                              height:src.height
                                         pixelFormat:src.pixelFormat
                                               usage:reqIn | MTLTextureUsageShaderRead
                                               label:@"ObeliskHost.SpatialInput"];
            if (scalerInput != nil) {
                if (![self encodeCopyFrom:src to:scalerInput commandBuffer:cb blitPipeline:&blitPso blitPipelineFormat:&blitFmt]) {
                    scalerInput = nil;
                }
            }
        }

        BOOL directOut = (dst.storageMode == MTLStorageModePrivate) && ((dst.usage & reqOut) == reqOut);
        id<MTLTexture> scalerOutput = directOut
            ? dst
            : [self ensurePrivateTexture:&spOutTex
                                   width:dst.width
                                  height:dst.height
                             pixelFormat:dst.pixelFormat
                                   usage:reqOut | MTLTextureUsageShaderRead
                                   label:@"ObeliskHost.SpatialOutput"];

        if (scalerInput != nil && scalerOutput != nil) {
            scaler.inputContentWidth = src.width;
            scaler.inputContentHeight = src.height;
            scaler.colorTexture = scalerInput;
            scaler.outputTexture = scalerOutput;
            [scaler encodeToCommandBuffer:cb];
            scaler.colorTexture = nil;
            scaler.outputTexture = nil;
            if (directOut) {
                encodedCopyOk = YES;
            } else {
                encodedCopyOk = [self encodeCopyFrom:scalerOutput to:dst commandBuffer:cb blitPipeline:&blitPso blitPipelineFormat:&blitFmt];
            }
            if (encodedCopyOk) {
                res.usedSpatialScaler = YES;
                addSpatialScaled += 1;
            }
        } else {
            encodedCopyOk = [self encodeCopyFrom:src to:dst commandBuffer:cb blitPipeline:&blitPso blitPipelineFormat:&blitFmt];
            if (encodedCopyOk) {
                res.usedDirectScanout = YES;
                addDirectScanout += 1;
            }
        }
    } else {
        encodedCopyOk = [self encodeCopyFrom:src to:dst commandBuffer:cb blitPipeline:&blitPso blitPipelineFormat:&blitFmt];
        if (encodedCopyOk) {
            res.usedDirectScanout = YES;
            addDirectScanout += 1;
        }
    }

    if (!encodedCopyOk) {
        if (outResult != NULL) {
            memset(outResult, 0, sizeof(*outResult));
        }
        return NO;
    }

    uint64_t signalValue = (isFlush && pendingSignalValue > 0)
        ? pendingSignalValue
        : [self nextSignalValue];
    [cb encodeSignalEvent:_sharedEvent value:signalValue];
    res.signalValue = signalValue;

    if (drawable != nil) {
        [cb presentDrawable:drawable];
    }

    os_unfair_lock_lock(&_lock);
    if (_shutDown) {
        os_unfair_lock_unlock(&_lock);
        if (outResult != NULL) {
            memset(outResult, 0, sizeof(*outResult));
        }
        return NO;
    }

    if (_resourceEpoch == resourceEpoch) {
        _spatialScaler = spatialScaler;
        _spatialInputFormat = spInFmt;
        _spatialOutputFormat = spOutFmt;
        _spatialInputWidth = spInW;
        _spatialInputHeight = spInH;
        _spatialOutputWidth = spOutW;
        _spatialOutputHeight = spOutH;
        _spatialInputTexture = spInTex;
        _spatialOutputTexture = spOutTex;
        _fgHistoryTexture = fgHistory;
        _frameInterpolator = frameInterp;
        _interpInputFormat = interpInFmt;
        _interpOutputFormat = interpOutFmt;
        _interpInputWidth = interpInW;
        _interpInputHeight = interpInH;
        _interpOutputWidth = interpOutW;
        _interpOutputHeight = interpOutH;
        _blitPipeline = blitPso;
        _blitPipelineFormat = blitFmt;
        _belowRefreshStreak = belowStreak;
        _atRefreshStreak = atStreak;
    }

    _stats.fgHistoryAllocations += addFgAllocations;
    _stats.fgHistoryBlits += addFgBlits;
    _stats.fgHistoryBlitsSkippedAtRefresh += addFgSkipped;
    _stats.directMetalFXInputs += addDirectMetalFXInputs;
    _stats.spatialScaledPresents += addSpatialScaled;
    _stats.directScanoutPresents += addDirectScanout;
    _stats.framesPresented += 1;
    if (isFlush) {
        _stats.displayLinkPresents += 1;
        if (_pendingSurface == surface && _pendingSignalValue == pendingSignalValue) {
            _pendingSurface = nil;
            _pendingLayer = nil;
            _pendingDeltaTimeSeconds = 0.0;
            _pendingWaitEventValue = 0;
            _pendingSignalValue = 0;
        }
    } else {
        _stats.immediatePresents += 1;
    }

    _ObeliskInFlightState *flight = _inFlightState;
    atomic_fetch_add_explicit(&flight->inFlight, 1, memory_order_acq_rel);
    dispatch_group_enter(flight->group);
    [cb addCompletedHandler:^(__unused id<MTLCommandBuffer> completed) {
        atomic_fetch_sub_explicit(&flight->inFlight, 1, memory_order_acq_rel);
        dispatch_group_leave(flight->group);
    }];

    res.succeeded = YES;
    res.presentedImmediately = !isFlush;
    os_unfair_lock_unlock(&_lock);

    [cb commit];

    if (outResult != NULL) {
        *outResult = res;
    }
    return YES;
}

- (BOOL)presentSurface:(ObeliskImportedSurface *)surface
               toLayer:(CAMetalLayer *)layer
      deltaTimeSeconds:(double)deltaTimeSeconds
        waitEventValue:(uint64_t)waitEventValue
                result:(nullable ObeliskPresentResult *)outResult {
    pthread_mutex_lock(&_presentMutex);
    BOOL ok = [self presentLockedSurface:surface
                                 toLayer:layer
                               toTexture:nil
                        deltaTimeSeconds:deltaTimeSeconds
                          waitEventValue:waitEventValue
                      pendingSignalValue:0
                      isDisplayLinkFlush:NO
                                  result:outResult];
    pthread_mutex_unlock(&_presentMutex);
    return ok;
}

- (BOOL)presentSurface:(ObeliskImportedSurface *)surface
             toTexture:(id<MTLTexture>)destinationTexture
      deltaTimeSeconds:(double)deltaTimeSeconds
        waitEventValue:(uint64_t)waitEventValue
                result:(nullable ObeliskPresentResult *)outResult {
    pthread_mutex_lock(&_presentMutex);
    BOOL ok = [self presentLockedSurface:surface
                                 toLayer:nil
                               toTexture:destinationTexture
                        deltaTimeSeconds:deltaTimeSeconds
                          waitEventValue:waitEventValue
                      pendingSignalValue:0
                      isDisplayLinkFlush:NO
                                  result:outResult];
    pthread_mutex_unlock(&_presentMutex);
    return ok;
}

- (BOOL)notifyDisplayLinkTickWithDeltaTime:(double)deltaTimeSeconds {
    pthread_mutex_lock(&_presentMutex);
    os_unfair_lock_lock(&_lock);
    BOOL shutDown = _shutDown;
    ObeliskImportedSurface *surface = _pendingSurface;
    CAMetalLayer *layer = _pendingLayer;
    double pendingDt = _pendingDeltaTimeSeconds;
    uint64_t waitVal = _pendingWaitEventValue;
    uint64_t pendingSig = _pendingSignalValue;
    os_unfair_lock_unlock(&_lock);

    if (shutDown || surface == nil || layer == nil) {
        pthread_mutex_unlock(&_presentMutex);
        return NO;
    }

    double dt = (isfinite(pendingDt) && pendingDt > 0.0)
        ? pendingDt
        : ((isfinite(deltaTimeSeconds) && deltaTimeSeconds > 0.0) ? deltaTimeSeconds : 0.0);

    BOOL ok = [self presentLockedSurface:surface
                                 toLayer:layer
                               toTexture:nil
                        deltaTimeSeconds:dt
                          waitEventValue:waitVal
                      pendingSignalValue:pendingSig
                      isDisplayLinkFlush:YES
                                  result:NULL];
    pthread_mutex_unlock(&_presentMutex);
    return ok;
}

- (void)trimTransientResources {
    os_unfair_lock_lock(&_lock);
    _resourceEpoch += 1;
    _fgHistoryTexture = nil;
    _frameInterpolator = nil;
    _spatialInputTexture = nil;
    _spatialOutputTexture = nil;
    _belowRefreshStreak = 0;
    _atRefreshStreak = 0;
    os_unfair_lock_unlock(&_lock);

    if (_presentMutexInit && pthread_mutex_trylock(&_presentMutex) == 0) {
        os_unfair_lock_lock(&_lock);
        id<MTLFXSpatialScaler> scaler = _spatialScaler;
        os_unfair_lock_unlock(&_lock);
        if (scaler != nil) {
            scaler.colorTexture = nil;
            scaler.outputTexture = nil;
        }
        pthread_mutex_unlock(&_presentMutex);
    }
}

- (ObeliskHostFrameStats)frameStats {
    os_unfair_lock_lock(&_lock);
    ObeliskHostFrameStats copy = _stats;
    copy.inFlightFrames = (uint32_t)atomic_load_explicit(&_inFlightState->inFlight, memory_order_acquire);
    copy.hasFgHistoryAllocated = (_fgHistoryTexture != nil);
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (void)waitUntilIdle {
    _ObeliskInFlightState *flight = _inFlightState;
    if (flight != nil) {
        dispatch_group_wait(flight->group, DISPATCH_TIME_FOREVER);
    }
}

- (void)shutdown {
    os_unfair_lock_lock(&_lock);
    if (_shutDown) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _shutDown = YES;
    _resourceEpoch += 1;
    uint64_t unblockWait = _maxWaitEventValue;
    uint64_t pendingSig = _pendingSignalValue;
    _pendingSurface = nil;
    _pendingLayer = nil;
    _pendingDeltaTimeSeconds = 0.0;
    _pendingWaitEventValue = 0;
    _pendingSignalValue = 0;
    _metalLayer = nil;
    _spatialScaler = nil;
    _spatialInputTexture = nil;
    _spatialOutputTexture = nil;
    _fgHistoryTexture = nil;
    _frameInterpolator = nil;
    _blitPipeline = nil;
    os_unfair_lock_unlock(&_lock);

    if (unblockWait > 0 && _sharedEvent.signaledValue < unblockWait) {
        _sharedEvent.signaledValue = unblockWait;
    }

    _ObeliskInFlightState *flight = _inFlightState;
    if (flight != nil) {
        dispatch_group_wait(flight->group, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }

    if (pendingSig > 0 && _sharedEvent.signaledValue < pendingSig) {
        _sharedEvent.signaledValue = pendingSig;
    }
}

@end

ObeliskHostRef obelisk_host_create(void) {
    ObeliskMetalHost *host = [[ObeliskMetalHost alloc] init];
    if (host == nil) {
        return NULL;
    }
    return (__bridge_retained ObeliskHostRef)host;
}

void obelisk_host_destroy(ObeliskHostRef host) {
    if (host == NULL) {
        return;
    }
    ObeliskMetalHost *obj = (__bridge_transfer ObeliskMetalHost *)host;
    [obj shutdown];
}

void *obelisk_host_device_raw(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return (__bridge void *)obj.device;
}

void *obelisk_host_command_queue_raw(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return (__bridge void *)obj.commandQueue;
}

void *obelisk_host_shared_event_raw(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return (__bridge void *)obj.sharedEvent;
}

uint64_t obelisk_host_next_signal_value(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return [obj nextSignalValue];
}

void obelisk_host_wait_idle(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    [obj waitUntilIdle];
}

ObeliskSurfaceRef obelisk_host_create_private_backbuffer(
    ObeliskHostRef host,
    uint32_t width,
    uint32_t height,
    uint32_t metalPixelFormat
) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    ObeliskImportedSurface *surface = [obj createPrivateBackbufferWithWidth:width
                                                                    height:height
                                                               pixelFormat:(MTLPixelFormat)metalPixelFormat];
    if (surface == nil) {
        return NULL;
    }
    return (__bridge_retained ObeliskSurfaceRef)surface;
}

ObeliskSurfaceRef obelisk_host_import_private_texture(
    ObeliskHostRef host,
    void *metalTexturePtr
) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    id<MTLTexture> tex = (__bridge id<MTLTexture>)metalTexturePtr;
    ObeliskImportedSurface *surface = [obj importPrivateTexture:tex];
    if (surface == nil) {
        return NULL;
    }
    return (__bridge_retained ObeliskSurfaceRef)surface;
}

ObeliskSurfaceRef obelisk_host_import_iosurface(
    ObeliskHostRef host,
    IOSurfaceRef ioSurface,
    uint32_t metalPixelFormat,
    uint64_t metalTextureUsage
) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    ObeliskImportedSurface *surface = [obj importIOSurface:ioSurface
                                               pixelFormat:(MTLPixelFormat)metalPixelFormat
                                                     usage:(MTLTextureUsage)metalTextureUsage];
    if (surface == nil) {
        return NULL;
    }
    return (__bridge_retained ObeliskSurfaceRef)surface;
}

ObeliskSurfaceRef obelisk_host_import_iosurface_mach_port(
    ObeliskHostRef host,
    mach_port_t machPort,
    uint32_t metalPixelFormat,
    uint64_t metalTextureUsage
) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    ObeliskImportedSurface *surface = [obj importIOSurfaceMachPort:machPort
                                                       pixelFormat:(MTLPixelFormat)metalPixelFormat
                                                             usage:(MTLTextureUsage)metalTextureUsage];
    if (surface == nil) {
        return NULL;
    }
    return (__bridge_retained ObeliskSurfaceRef)surface;
}

void *obelisk_surface_texture_raw(ObeliskSurfaceRef surface) {
    ObeliskImportedSurface *obj = (__bridge ObeliskImportedSurface *)surface;
    return (__bridge void *)obj.texture;
}

bool obelisk_surface_is_zero_copy_private(ObeliskSurfaceRef surface) {
    ObeliskImportedSurface *obj = (__bridge ObeliskImportedSurface *)surface;
    return obj.isZeroCopyPrivate ? true : false;
}

uint32_t obelisk_surface_width(ObeliskSurfaceRef surface) {
    ObeliskImportedSurface *obj = (__bridge ObeliskImportedSurface *)surface;
    return obj.width;
}

uint32_t obelisk_surface_height(ObeliskSurfaceRef surface) {
    ObeliskImportedSurface *obj = (__bridge ObeliskImportedSurface *)surface;
    return obj.height;
}

void obelisk_surface_release(ObeliskSurfaceRef surface) {
    if (surface == NULL) {
        return;
    }
    ObeliskImportedSurface *obj = (__bridge_transfer ObeliskImportedSurface *)surface;
    (void)obj;
}

void obelisk_host_configure_presenter(ObeliskHostRef host, ObeliskPresenterConfig config) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    [obj configurePresenter:config];
}

void obelisk_host_attach_metal_layer(ObeliskHostRef host, void *caMetalLayerPtr) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    CAMetalLayer *layer = (__bridge CAMetalLayer *)caMetalLayerPtr;
    [obj attachMetalLayer:layer];
}

ObeliskPresentResult obelisk_host_present_to_layer(
    ObeliskHostRef host,
    ObeliskSurfaceRef surface,
    void *caMetalLayerPtr,
    double deltaTimeSeconds,
    uint64_t waitEventValue
) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    ObeliskImportedSurface *surf = (__bridge ObeliskImportedSurface *)surface;
    CAMetalLayer *layer = (__bridge CAMetalLayer *)caMetalLayerPtr;
    ObeliskPresentResult result;
    memset(&result, 0, sizeof(result));
    [obj presentSurface:surf
                toLayer:layer
       deltaTimeSeconds:deltaTimeSeconds
         waitEventValue:waitEventValue
                 result:&result];
    return result;
}

ObeliskPresentResult obelisk_host_present_to_texture(
    ObeliskHostRef host,
    ObeliskSurfaceRef surface,
    void *destinationTexturePtr,
    double deltaTimeSeconds,
    uint64_t waitEventValue
) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    ObeliskImportedSurface *surf = (__bridge ObeliskImportedSurface *)surface;
    id<MTLTexture> dst = (__bridge id<MTLTexture>)destinationTexturePtr;
    ObeliskPresentResult result;
    memset(&result, 0, sizeof(result));
    [obj presentSurface:surf
              toTexture:dst
       deltaTimeSeconds:deltaTimeSeconds
         waitEventValue:waitEventValue
                 result:&result];
    return result;
}

bool obelisk_host_notify_display_link_tick(ObeliskHostRef host, double deltaTimeSeconds) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return [obj notifyDisplayLinkTickWithDeltaTime:deltaTimeSeconds] ? true : false;
}

void obelisk_host_trim_transient_resources(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    [obj trimTransientResources];
}

ObeliskHostFrameStats obelisk_host_get_frame_stats(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return obj.frameStats;
}

bool obelisk_host_supports_spatial_scaler(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return obj.supportsSpatialScaler ? true : false;
}

bool obelisk_host_supports_frame_interpolator(ObeliskHostRef host) {
    ObeliskMetalHost *obj = (__bridge ObeliskMetalHost *)host;
    return obj.supportsFrameInterpolator ? true : false;
}
