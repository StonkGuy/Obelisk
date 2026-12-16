#import "ObeliskHost.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

@implementation ObeliskAudioRouter

- (instancetype)init {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    dispatch_queue_attr_t outAttr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_queue_attr_t inAttr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);

    _outputQueue = dispatch_queue_create("com.zagrios.obelisk.host.audio.output", outAttr);
    _inputQueue = dispatch_queue_create("com.zagrios.obelisk.host.audio.input", inAttr);
    return self;
}

@end

struct ObeliskAudioRingOpaque {
    int16_t *buffer;
    size_t capacityFrames;
    size_t mask;
    uint32_t channels;
    _Atomic size_t head;
    _Atomic size_t tail;
};

static size_t nextPowerOfTwo(size_t value) {
    if (value <= 1) {
        return 1;
    }
    size_t p = 1;
    while (p < value) {
        if (p > SIZE_MAX / 2) {
            return 0;
        }
        p <<= 1;
    }
    return p;
}

ObeliskAudioRouterRef obelisk_audio_router_create(void) {
    ObeliskAudioRouter *router = [[ObeliskAudioRouter alloc] init];
    return (__bridge_retained ObeliskAudioRouterRef)router;
}

dispatch_queue_t obelisk_audio_router_output_queue(ObeliskAudioRouterRef router) {
    ObeliskAudioRouter *obj = (__bridge ObeliskAudioRouter *)router;
    return obj.outputQueue;
}

dispatch_queue_t obelisk_audio_router_input_queue(ObeliskAudioRouterRef router) {
    ObeliskAudioRouter *obj = (__bridge ObeliskAudioRouter *)router;
    return obj.inputQueue;
}

void obelisk_audio_router_destroy(ObeliskAudioRouterRef router) {
    if (router == NULL) {
        return;
    }
    ObeliskAudioRouter *obj = (__bridge_transfer ObeliskAudioRouter *)router;
    (void)obj;
}

ObeliskAudioRingRef obelisk_audio_ring_create(size_t capacityFrames, uint32_t channels) {
    if (capacityFrames == 0 || channels == 0 || channels > 16) {
        return NULL;
    }
    size_t pow2 = nextPowerOfTwo(capacityFrames);
    if (pow2 == 0 || pow2 > SIZE_MAX / (sizeof(int16_t) * channels)) {
        return NULL;
    }

    struct ObeliskAudioRingOpaque *ring = calloc(1, sizeof(struct ObeliskAudioRingOpaque));
    if (ring == NULL) {
        return NULL;
    }
    ring->buffer = calloc(pow2 * channels, sizeof(int16_t));
    if (ring->buffer == NULL) {
        free(ring);
        return NULL;
    }
    ring->capacityFrames = pow2;
    ring->mask = pow2 - 1;
    ring->channels = channels;
    atomic_init(&ring->head, 0);
    atomic_init(&ring->tail, 0);
    return ring;
}

size_t obelisk_audio_ring_write(ObeliskAudioRingRef ring, const int16_t *samples, size_t frameCount) {
    if (ring == NULL || samples == NULL || frameCount == 0) {
        return 0;
    }

    size_t tail = atomic_load_explicit(&ring->tail, memory_order_relaxed);
    size_t head = atomic_load_explicit(&ring->head, memory_order_acquire);
    size_t used = tail - head;
    size_t freeFrames = ring->capacityFrames - used;
    size_t toWrite = frameCount < freeFrames ? frameCount : freeFrames;
    if (toWrite == 0) {
        return 0;
    }

    size_t startIdx = tail & ring->mask;
    size_t firstPart = ring->capacityFrames - startIdx;
    if (firstPart > toWrite) {
        firstPart = toWrite;
    }
    size_t secondPart = toWrite - firstPart;
    size_t ch = ring->channels;

    memcpy(ring->buffer + (startIdx * ch), samples, firstPart * ch * sizeof(int16_t));
    if (secondPart > 0) {
        memcpy(ring->buffer, samples + (firstPart * ch), secondPart * ch * sizeof(int16_t));
    }

    atomic_store_explicit(&ring->tail, tail + toWrite, memory_order_release);
    return toWrite;
}

size_t obelisk_audio_ring_read(ObeliskAudioRingRef ring, int16_t *outSamples, size_t maxFrames) {
    if (ring == NULL || outSamples == NULL || maxFrames == 0) {
        return 0;
    }

    size_t head = atomic_load_explicit(&ring->head, memory_order_relaxed);
    size_t tail = atomic_load_explicit(&ring->tail, memory_order_acquire);
    size_t avail = tail - head;
    size_t toRead = maxFrames < avail ? maxFrames : avail;
    if (toRead == 0) {
        return 0;
    }

    size_t startIdx = head & ring->mask;
    size_t firstPart = ring->capacityFrames - startIdx;
    if (firstPart > toRead) {
        firstPart = toRead;
    }
    size_t secondPart = toRead - firstPart;
    size_t ch = ring->channels;

    memcpy(outSamples, ring->buffer + (startIdx * ch), firstPart * ch * sizeof(int16_t));
    if (secondPart > 0) {
        memcpy(outSamples + (firstPart * ch), ring->buffer, secondPart * ch * sizeof(int16_t));
    }

    atomic_store_explicit(&ring->head, head + toRead, memory_order_release);
    return toRead;
}

size_t obelisk_audio_ring_available(ObeliskAudioRingRef ring) {
    if (ring == NULL) {
        return 0;
    }
    size_t tail = atomic_load_explicit(&ring->tail, memory_order_acquire);
    size_t head = atomic_load_explicit(&ring->head, memory_order_acquire);
    return tail - head;
}

void obelisk_audio_ring_reset(ObeliskAudioRingRef ring) {
    if (ring == NULL) {
        return;
    }
    atomic_store_explicit(&ring->head, 0, memory_order_release);
    atomic_store_explicit(&ring->tail, 0, memory_order_release);
}

void obelisk_audio_ring_destroy(ObeliskAudioRingRef ring) {
    if (ring == NULL) {
        return;
    }
    free(ring->buffer);
    free(ring);
}
