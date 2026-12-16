#import "ObeliskHost.h"
#import <os/lock.h>

static ObeliskScreenMetrics queryPrimaryNSScreenMetrics(uint64_t nextGeneration, uint64_t nextQueryCount) {
    ObeliskScreenMetrics metrics = {
        .backingScaleFactor = 1.0,
        .refreshRateHz = 60.0,
        .pixelWidth = 0,
        .pixelHeight = 0,
        .displayID = 0,
        .generation = nextGeneration,
        .screenQueryCount = nextQueryCount,
    };

    NSScreen *screen = [NSScreen screens].firstObject ?: [NSScreen mainScreen];
    if (screen == nil) {
        return metrics;
    }

    CGFloat scale = screen.backingScaleFactor;
    if (scale > 0.0) {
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

@implementation ObeliskScreenCache {
    os_unfair_lock _lock;
    ObeliskScreenMetrics _cached;
    ObeliskScreenMetricsProvider _provider;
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
    [self refreshLockedWithIncrement:YES];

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

- (void)refreshLockedWithIncrement:(BOOL)incrementQueryCount {
    uint64_t nextGen = _cached.generation + 1;
    uint64_t nextQueries = incrementQueryCount ? (_cached.screenQueryCount + 1) : _cached.screenQueryCount;

    ObeliskScreenMetrics fresh;
    if (_provider != nil) {
        fresh = _provider();
        if (fresh.backingScaleFactor <= 0.0) {
            fresh.backingScaleFactor = 1.0;
        }
        if (fresh.refreshRateHz <= 0.0) {
            fresh.refreshRateHz = 60.0;
        }
        fresh.generation = nextGen;
        fresh.screenQueryCount = nextQueries;
    } else {
        fresh = queryPrimaryNSScreenMetrics(nextGen, nextQueries);
    }
    _cached = fresh;
}

- (ObeliskScreenMetrics)currentMetrics {
    os_unfair_lock_lock(&_lock);
    ObeliskScreenMetrics copy = _cached;
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (void)invalidate {
    os_unfair_lock_lock(&_lock);
    [self refreshLockedWithIncrement:YES];
    os_unfair_lock_unlock(&_lock);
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
