#import "ObeliskHost.h"
#import <CoreGraphics/CoreGraphics.h>
#import <os/lock.h>
#include <math.h>

static ObeliskScreenMetrics queryNSScreenMetricsOnMainThread(uint32_t targetDisplayID) {
    ObeliskScreenMetrics metrics = {
        .backingScaleFactor = 1.0,
        .refreshRateHz = 60.0,
        .pixelWidth = 0,
        .pixelHeight = 0,
        .displayID = 0,
        .generation = 0,
        .screenQueryCount = 0,
    };

    NSArray<NSScreen *> *screens = [NSScreen screens];
    NSScreen *screen = nil;
    if (targetDisplayID != 0) {
        for (NSScreen *candidate in screens) {
            NSNumber *num = candidate.deviceDescription[@"NSScreenNumber"];
            if (num != nil && num.unsignedIntValue == targetDisplayID) {
                screen = candidate;
                break;
            }
        }
    }
    if (screen == nil) {
        screen = screens.firstObject ?: [NSScreen mainScreen];
    }
    if (screen == nil) {
        return metrics;
    }

    CGFloat scale = screen.backingScaleFactor;
    if (isfinite((double)scale) && scale > 0.0) {
        metrics.backingScaleFactor = (double)scale;
    }

    NSInteger maxFps = screen.maximumFramesPerSecond;
    if (maxFps > 0) {
        metrics.refreshRateHz = (double)maxFps;
    }

    NSRect frame = screen.frame;
    if (frame.size.width > 0.0 && frame.size.height > 0.0) {
        metrics.pixelWidth = (uint32_t)llround((double)frame.size.width * metrics.backingScaleFactor);
        metrics.pixelHeight = (uint32_t)llround((double)frame.size.height * metrics.backingScaleFactor);
    }

    NSNumber *screenNumber = screen.deviceDescription[@"NSScreenNumber"];
    if (screenNumber != nil) {
        metrics.displayID = screenNumber.unsignedIntValue;
    }
    return metrics;
}

static ObeliskScreenMetrics queryCGDisplayMetricsThreadSafe(uint32_t targetDisplayID) {
    ObeliskScreenMetrics metrics = {
        .backingScaleFactor = 1.0,
        .refreshRateHz = 60.0,
        .pixelWidth = 0,
        .pixelHeight = 0,
        .displayID = 0,
        .generation = 0,
        .screenQueryCount = 0,
    };

    CGDirectDisplayID did = targetDisplayID != 0 ? (CGDirectDisplayID)targetDisplayID : CGMainDisplayID();
    if (did == kCGNullDirectDisplay) {
        did = CGMainDisplayID();
    }
    CGDisplayModeRef mode = did != kCGNullDirectDisplay ? CGDisplayCopyDisplayMode(did) : NULL;
    if (mode == NULL && did != CGMainDisplayID()) {
        did = CGMainDisplayID();
        mode = did != kCGNullDirectDisplay ? CGDisplayCopyDisplayMode(did) : NULL;
    }
    metrics.displayID = (uint32_t)did;
    if (mode == NULL) {
        return metrics;
    }

    size_t w = CGDisplayModeGetWidth(mode);
    size_t h = CGDisplayModeGetHeight(mode);
    size_t pw = CGDisplayModeGetPixelWidth(mode);
    size_t ph = CGDisplayModeGetPixelHeight(mode);
    double hz = CGDisplayModeGetRefreshRate(mode);
    CGDisplayModeRelease(mode);

    if (w > 0 && pw > 0) {
        metrics.backingScaleFactor = (double)pw / (double)w;
    }
    if (pw > 0 && ph > 0) {
        metrics.pixelWidth = (uint32_t)pw;
        metrics.pixelHeight = (uint32_t)ph;
    } else if (w > 0 && h > 0) {
        metrics.pixelWidth = (uint32_t)w;
        metrics.pixelHeight = (uint32_t)h;
    }
    if (isfinite(hz) && hz > 0.0) {
        metrics.refreshRateHz = hz;
    }
    return metrics;
}

@implementation ObeliskScreenCache {
    os_unfair_lock _lock;
    ObeliskScreenMetrics _cached;
    ObeliskScreenMetricsProvider _provider;
    uint32_t _targetDisplayID;
    id<NSObject> _observer;
}

- (instancetype)init {
    return [self initWithScreenProvider:nil];
}

- (instancetype)initWithScreenProvider:(nullable ObeliskScreenMetricsProvider)provider {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    _lock = OS_UNFAIR_LOCK_INIT;
    _provider = [provider copy];
    _targetDisplayID = 0;
    [self refreshWithIncrement:YES];

    __weak typeof(self) weakSelf = self;
    _observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSApplicationDidChangeScreenParametersNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (strongSelf != nil) {
                        [strongSelf invalidate];
                    }
                }];
    return self;
}

- (void)dealloc {
    if (_observer != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:_observer];
        _observer = nil;
    }
}

- (void)refreshWithIncrement:(BOOL)incrementQueryCount {
    os_unfair_lock_lock(&_lock);
    ObeliskScreenMetricsProvider provider = _provider;
    uint32_t targetID = _targetDisplayID;
    os_unfair_lock_unlock(&_lock);

    ObeliskScreenMetrics fresh;
    if (provider != nil) {
        fresh = provider();
        if (!isfinite(fresh.backingScaleFactor) || fresh.backingScaleFactor <= 0.0) {
            fresh.backingScaleFactor = 1.0;
        }
        if (!isfinite(fresh.refreshRateHz) || fresh.refreshRateHz <= 0.0) {
            fresh.refreshRateHz = 60.0;
        }
    } else if ([NSThread isMainThread]) {
        fresh = queryNSScreenMetricsOnMainThread(targetID);
    } else {
        fresh = queryCGDisplayMetricsThreadSafe(targetID);
    }

    os_unfair_lock_lock(&_lock);
    uint64_t nextGen = _cached.generation + 1;
    uint64_t nextQueries = incrementQueryCount ? (_cached.screenQueryCount + 1) : _cached.screenQueryCount;
    fresh.generation = nextGen;
    fresh.screenQueryCount = nextQueries;
    _cached = fresh;
    os_unfair_lock_unlock(&_lock);
}

- (uint32_t)targetDisplayID {
    os_unfair_lock_lock(&_lock);
    uint32_t did = _targetDisplayID;
    os_unfair_lock_unlock(&_lock);
    return did;
}

- (void)setTargetDisplayID:(uint32_t)displayID {
    os_unfair_lock_lock(&_lock);
    BOOL changed = (_targetDisplayID != displayID);
    _targetDisplayID = displayID;
    os_unfair_lock_unlock(&_lock);
    if (changed) {
        [self refreshWithIncrement:YES];
    }
}

- (ObeliskScreenMetrics)currentMetrics {
    os_unfair_lock_lock(&_lock);
    ObeliskScreenMetrics copy = _cached;
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (void)invalidate {
    [self refreshWithIncrement:YES];
}

@end

ObeliskScreenCacheRef obelisk_screen_cache_create(void) {
    ObeliskScreenCache *cache = [[ObeliskScreenCache alloc] init];
    return (__bridge_retained ObeliskScreenCacheRef)cache;
}

ObeliskScreenMetrics obelisk_screen_cache_metrics(ObeliskScreenCacheRef cache) {
    ObeliskScreenCache *obj = (__bridge ObeliskScreenCache *)cache;
    return obj.currentMetrics;
}

void obelisk_screen_cache_set_display_id(ObeliskScreenCacheRef cache, uint32_t displayID) {
    ObeliskScreenCache *obj = (__bridge ObeliskScreenCache *)cache;
    [obj setTargetDisplayID:displayID];
}

void obelisk_screen_cache_invalidate(ObeliskScreenCacheRef cache) {
    ObeliskScreenCache *obj = (__bridge ObeliskScreenCache *)cache;
    [obj invalidate];
}

void obelisk_screen_cache_destroy(ObeliskScreenCacheRef cache) {
    if (cache == NULL) {
        return;
    }
    ObeliskScreenCache *obj = (__bridge_transfer ObeliskScreenCache *)cache;
    (void)obj;
}
