// Obelisk FX Metal nil-resource guard (libobelisk_metal_guard.dylib)
//
// Under D3DMetal with DirectX Raytracing enabled, some games pass sparse
// resource/heap arrays containing nil entries to Metal command encoders'
// useResources:count:usage: / useHeaps:count: / useResource:usage: selectors,
// triggering an immediate driver crash inside AGXMetal.
//
// This dylib interposes dlopen (via dlopen_from so @rpath/@loader_path remain
// intact), waits for AGXMetal to load, and wraps those selectors on concrete
// AGX*CommandEncoder classes to compact out nil entries with a zero-allocation
// fast path when no nil entries are present.
//
// Opt out via OBELISK_METAL_GUARD=0.

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { \
        const void *replacement; \
        const void *replacee; \
    } _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(unsigned long)&_replacement, \
        (const void *)(unsigned long)&_replacee \
    };

// Apple private libc/dyld symbol available on all macOS versions; preserves the
// caller's image header for @rpath / @loader_path / @executable_path lookup.
extern void *dlopen_from(const char *path, int mode, void *addressInCaller);

typedef unsigned long NSUInteger;
typedef NSUInteger MTLResourceUsage;
typedef NSUInteger MTLRenderStages;

// Dynamic ObjC runtime symbols so this dylib works cleanly in early Wine/Rosetta
// load order without requiring eager framework initialization.
// IMPORTANT: Never use objc_copyClassList() — on macOS 27+, it calls
// realizeAllClasses() across every Swift/ObjC framework in the dyld shared cache
// (e.g. BiomeStreams) and aborts during early initialization. Instead we inspect
// only the loaded AGXMetal image via objc_copyClassNamesForImage() + objc_getClass().
static const char **(*fn_objc_copyClassNamesForImage)(const char *image, unsigned int *outCount) = NULL;
static Class (*fn_objc_getClass)(const char *name) = NULL;
static SEL (*fn_sel_registerName)(const char *str) = NULL;
static Method (*fn_class_getInstanceMethod)(Class cls, SEL name) = NULL;
static IMP (*fn_method_getImplementation)(Method m) = NULL;
static IMP (*fn_method_setImplementation)(Method m, IMP imp) = NULL;
static Class (*fn_object_getClass)(id obj) = NULL;
static Class (*fn_class_getSuperclass)(Class cls) = NULL;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static bool g_disabled = false;
static bool g_patched = false;

enum {
    SLOT_USE_RES = 0,
    SLOT_USE_RES_STAGES = 1,
    SLOT_USE_RESOURCES = 2,
    SLOT_USE_RESOURCES_STAGES = 3,
    SLOT_USE_HEAPS = 4,
    SLOT_USE_HEAPS_STAGES = 5,
    SLOT_COUNT = 6,
};

#define MAX_PATCHED_CLASSES 128

typedef struct {
    Class cls;
    IMP orig[SLOT_COUNT];
} PatchedClassEntry;

static PatchedClassEntry g_entries[MAX_PATCHED_CLASSES];
static size_t g_entry_count = 0;

static SEL g_sels[SLOT_COUNT] = {0};

static bool resolve_objc_runtime(void) {
    if (fn_objc_copyClassNamesForImage != NULL) {
        return true;
    }
    void *h = dlopen_from("/usr/lib/libobjc.A.dylib", RTLD_LAZY | RTLD_NOLOAD,
                          __builtin_return_address(0));
    if (h == NULL) {
        return false;
    }
    fn_objc_copyClassNamesForImage =
        (const char **(*)(const char *, unsigned int *))dlsym(h, "objc_copyClassNamesForImage");
    fn_objc_getClass = (Class (*)(const char *))dlsym(h, "objc_getClass");
    fn_sel_registerName = (SEL (*)(const char *))dlsym(h, "sel_registerName");
    fn_class_getInstanceMethod = (Method (*)(Class, SEL))dlsym(h, "class_getInstanceMethod");
    fn_method_getImplementation = (IMP (*)(Method))dlsym(h, "method_getImplementation");
    fn_method_setImplementation = (IMP (*)(Method, IMP))dlsym(h, "method_setImplementation");
    fn_object_getClass = (Class (*)(id))dlsym(h, "object_getClass");
    fn_class_getSuperclass = (Class (*)(Class))dlsym(h, "class_getSuperclass");

    if (!fn_objc_copyClassNamesForImage || !fn_objc_getClass || !fn_sel_registerName ||
        !fn_class_getInstanceMethod || !fn_method_getImplementation ||
        !fn_method_setImplementation || !fn_object_getClass || !fn_class_getSuperclass) {
        fn_objc_copyClassNamesForImage = NULL;
        return false;
    }

    g_sels[SLOT_USE_RES] = fn_sel_registerName("useResource:usage:");
    g_sels[SLOT_USE_RES_STAGES] = fn_sel_registerName("useResource:usage:stages:");
    g_sels[SLOT_USE_RESOURCES] = fn_sel_registerName("useResources:count:usage:");
    g_sels[SLOT_USE_RESOURCES_STAGES] = fn_sel_registerName("useResources:count:usage:stages:");
    g_sels[SLOT_USE_HEAPS] = fn_sel_registerName("useHeaps:count:");
    g_sels[SLOT_USE_HEAPS_STAGES] = fn_sel_registerName("useHeaps:count:stages:");
    return true;
}

static IMP lookup_orig_imp(id self, int slot) {
    Class cls = fn_object_getClass(self);
    size_t count = __atomic_load_n(&g_entry_count, __ATOMIC_ACQUIRE);
    while (cls != NULL) {
        for (size_t i = 0; i < count; i++) {
            if (g_entries[i].cls == cls && g_entries[i].orig[slot] != NULL) {
                return g_entries[i].orig[slot];
            }
        }
        cls = fn_class_getSuperclass(cls);
    }
    return NULL;
}

// Fast-path scan: returns true iff every entry in [0, count) is non-nil.
static inline bool all_non_nil(const id *items, NSUInteger count) {
    for (NSUInteger i = 0; i < count; i++) {
        if (items[i] == nil) {
            return false;
        }
    }
    return true;
}

static void guard_useResource_usage(id self, SEL _cmd, id resource, MTLResourceUsage usage) {
    if (resource == nil) {
        return;
    }
    IMP orig = lookup_orig_imp(self, SLOT_USE_RES);
    if (orig != NULL) {
        ((void (*)(id, SEL, id, MTLResourceUsage))orig)(self, _cmd, resource, usage);
    }
}

static void guard_useResource_usage_stages(id self, SEL _cmd, id resource,
                                           MTLResourceUsage usage, MTLRenderStages stages) {
    if (resource == nil) {
        return;
    }
    IMP orig = lookup_orig_imp(self, SLOT_USE_RES_STAGES);
    if (orig != NULL) {
        ((void (*)(id, SEL, id, MTLResourceUsage, MTLRenderStages))orig)(
            self, _cmd, resource, usage, stages);
    }
}

static void guard_useResources_count_usage(id self, SEL _cmd, const id *resources,
                                           NSUInteger count, MTLResourceUsage usage) {
    if (resources == NULL || count == 0) {
        return;
    }
    IMP orig = lookup_orig_imp(self, SLOT_USE_RESOURCES);
    if (orig == NULL) {
        return;
    }
    typedef void (*Fn)(id, SEL, const id *, NSUInteger, MTLResourceUsage);
    if (all_non_nil(resources, count)) {
        ((Fn)orig)(self, _cmd, resources, count, usage);
        return;
    }

    id stack_buf[256];
    id *buf = (count <= 256) ? stack_buf : (id *)malloc(count * sizeof(id));
    if (buf == NULL) {
        return;
    }
    NSUInteger kept = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (resources[i] != nil) {
            buf[kept++] = resources[i];
        }
    }
    if (kept > 0) {
        ((Fn)orig)(self, _cmd, buf, kept, usage);
    }
    if (buf != stack_buf) {
        free(buf);
    }
}

static void guard_useResources_count_usage_stages(id self, SEL _cmd, const id *resources,
                                                  NSUInteger count, MTLResourceUsage usage,
                                                  MTLRenderStages stages) {
    if (resources == NULL || count == 0) {
        return;
    }
    IMP orig = lookup_orig_imp(self, SLOT_USE_RESOURCES_STAGES);
    if (orig == NULL) {
        return;
    }
    typedef void (*Fn)(id, SEL, const id *, NSUInteger, MTLResourceUsage, MTLRenderStages);
    if (all_non_nil(resources, count)) {
        ((Fn)orig)(self, _cmd, resources, count, usage, stages);
        return;
    }

    id stack_buf[256];
    id *buf = (count <= 256) ? stack_buf : (id *)malloc(count * sizeof(id));
    if (buf == NULL) {
        return;
    }
    NSUInteger kept = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (resources[i] != nil) {
            buf[kept++] = resources[i];
        }
    }
    if (kept > 0) {
        ((Fn)orig)(self, _cmd, buf, kept, usage, stages);
    }
    if (buf != stack_buf) {
        free(buf);
    }
}

static void guard_useHeaps_count(id self, SEL _cmd, const id *heaps, NSUInteger count) {
    if (heaps == NULL || count == 0) {
        return;
    }
    IMP orig = lookup_orig_imp(self, SLOT_USE_HEAPS);
    if (orig == NULL) {
        return;
    }
    typedef void (*Fn)(id, SEL, const id *, NSUInteger);
    if (all_non_nil(heaps, count)) {
        ((Fn)orig)(self, _cmd, heaps, count);
        return;
    }

    id stack_buf[256];
    id *buf = (count <= 256) ? stack_buf : (id *)malloc(count * sizeof(id));
    if (buf == NULL) {
        return;
    }
    NSUInteger kept = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (heaps[i] != nil) {
            buf[kept++] = heaps[i];
        }
    }
    if (kept > 0) {
        ((Fn)orig)(self, _cmd, buf, kept);
    }
    if (buf != stack_buf) {
        free(buf);
    }
}

static void guard_useHeaps_count_stages(id self, SEL _cmd, const id *heaps,
                                        NSUInteger count, MTLRenderStages stages) {
    if (heaps == NULL || count == 0) {
        return;
    }
    IMP orig = lookup_orig_imp(self, SLOT_USE_HEAPS_STAGES);
    if (orig == NULL) {
        return;
    }
    typedef void (*Fn)(id, SEL, const id *, NSUInteger, MTLRenderStages);
    if (all_non_nil(heaps, count)) {
        ((Fn)orig)(self, _cmd, heaps, count, stages);
        return;
    }

    id stack_buf[256];
    id *buf = (count <= 256) ? stack_buf : (id *)malloc(count * sizeof(id));
    if (buf == NULL) {
        return;
    }
    NSUInteger kept = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (heaps[i] != nil) {
            buf[kept++] = heaps[i];
        }
    }
    if (kept > 0) {
        ((Fn)orig)(self, _cmd, buf, kept, stages);
    }
    if (buf != stack_buf) {
        free(buf);
    }
}

static IMP replacement_for_slot(int slot) {
    switch (slot) {
        case SLOT_USE_RES: return (IMP)guard_useResource_usage;
        case SLOT_USE_RES_STAGES: return (IMP)guard_useResource_usage_stages;
        case SLOT_USE_RESOURCES: return (IMP)guard_useResources_count_usage;
        case SLOT_USE_RESOURCES_STAGES: return (IMP)guard_useResources_count_usage_stages;
        case SLOT_USE_HEAPS: return (IMP)guard_useHeaps_count;
        case SLOT_USE_HEAPS_STAGES: return (IMP)guard_useHeaps_count_stages;
        default: return NULL;
    }
}

static bool is_agx_encoder_class_name(const char *name) {
    if (name == NULL) {
        return false;
    }
    return strncmp(name, "AGX", 3) == 0 && strstr(name, "CommandEncoder") != NULL;
}

static void patch_agx_image_locked(const char *image_path, bool *any_patched) {
    unsigned int class_count = 0;
    const char **names = fn_objc_copyClassNamesForImage(image_path, &class_count);
    if (names == NULL) {
        return;
    }

    for (unsigned int i = 0; i < class_count; i++) {
        const char *name = names[i];
        if (!is_agx_encoder_class_name(name)) {
            continue;
        }
        Class cls = fn_objc_getClass(name);
        if (cls == Nil) {
            continue;
        }

        // Check if already recorded.
        size_t existing = __atomic_load_n(&g_entry_count, __ATOMIC_RELAXED);
        bool seen = false;
        for (size_t j = 0; j < existing; j++) {
            if (g_entries[j].cls == cls) {
                seen = true;
                break;
            }
        }
        if (seen || existing >= MAX_PATCHED_CLASSES) {
            continue;
        }

        PatchedClassEntry entry;
        memset(&entry, 0, sizeof(entry));
        entry.cls = cls;

        bool cls_has_method = false;
        Method methods[SLOT_COUNT] = {0};
        for (int s = 0; s < SLOT_COUNT; s++) {
            Method m = fn_class_getInstanceMethod(cls, g_sels[s]);
            if (m == NULL) {
                continue;
            }
            // Only patch if the class defines the method directly (its IMP
            // differs from its superclass's IMP) so superclass chaining never
            // recurses into our wrapper.
            Class super_cls = fn_class_getSuperclass(cls);
            Method super_m = super_cls ? fn_class_getInstanceMethod(super_cls, g_sels[s]) : NULL;
            IMP imp = fn_method_getImplementation(m);
            IMP super_imp = super_m ? fn_method_getImplementation(super_m) : NULL;
            if (imp == NULL || imp == super_imp || imp == replacement_for_slot(s)) {
                continue;
            }
            entry.orig[s] = imp;
            methods[s] = m;
            cls_has_method = true;
        }

        if (!cls_has_method) {
            continue;
        }

        // Publish entry BEFORE swapping method IMPs so concurrent callers
        // immediately find the original IMP.
        g_entries[existing] = entry;
        __atomic_store_n(&g_entry_count, existing + 1, __ATOMIC_RELEASE);

        for (int s = 0; s < SLOT_COUNT; s++) {
            if (methods[s] != NULL) {
                fn_method_setImplementation(methods[s], replacement_for_slot(s));
            }
        }
        *any_patched = true;
    }

    free(names);
}

static void install_agx_guards_locked(void) {
    if (g_disabled || g_patched) {
        return;
    }

    uint32_t image_count = _dyld_image_count();
    bool has_agx = false;
    for (uint32_t i = 0; i < image_count; i++) {
        const char *img = _dyld_get_image_name(i);
        if (img != NULL && strstr(img, "AGXMetal") != NULL) {
            has_agx = true;
            break;
        }
    }
    if (!has_agx) {
        return;
    }
    if (!resolve_objc_runtime()) {
        return;
    }

    bool any_patched = false;
    for (uint32_t i = 0; i < image_count; i++) {
        const char *img = _dyld_get_image_name(i);
        if (img != NULL && strstr(img, "AGXMetal") != NULL) {
            patch_agx_image_locked(img, &any_patched);
        }
    }

    if (any_patched) {
        g_patched = true;
    }
}

static void *obelisk_dlopen(const char *path, int mode) {
    void *result = dlopen_from(path, mode, __builtin_return_address(0));
    if (result != NULL && path != NULL && !g_disabled && !g_patched) {
        if (strstr(path, "AGXMetal") != NULL || strstr(path, "D3DMetal") != NULL) {
            pthread_mutex_lock(&g_lock);
            install_agx_guards_locked();
            pthread_mutex_unlock(&g_lock);
        }
    }
    return result;
}

DYLD_INTERPOSE(obelisk_dlopen, dlopen)

__attribute__((constructor))
static void obelisk_metal_guard_init(void) {
    const char *env = getenv("OBELISK_METAL_GUARD");
    if (env != NULL && strcmp(env, "0") == 0) {
        g_disabled = true;
        return;
    }
    // Only patch if AGXMetal is already mapped; otherwise obelisk_dlopen()
    // installs the guards lazily when Metal loads the AGXMetal driver bundle.
    pthread_mutex_lock(&g_lock);
    install_agx_guards_locked();
    pthread_mutex_unlock(&g_lock);
}
